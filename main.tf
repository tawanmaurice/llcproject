############################
# Providers & versions
############################
terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws     = { source = "hashicorp/aws", version = ">= 5.50.0" }
    archive = { source = "hashicorp/archive", version = ">= 2.4.0" }
    local   = { source = "hashicorp/local", version = ">= 2.5.0" }
  }
}

provider "aws" {
  region = var.aws_region
}

############################
# S3 uploads bucket (KEEP the same bucket)
############################
# Use the exact existing bucket name to avoid replacement.
resource "aws_s3_bucket" "uploads" {
  bucket = "bedrock-llm-demo-uploads-bb8c44e5"

  # Safety: avoid accidental destroy. You can remove later if you want.
  lifecycle {
    prevent_destroy = true
    # Ignore server-side bits that AWS may add without our config (prevents needless diffs)
    ignore_changes = [
      grant,
      lifecycle_rule,
      logging,
      object_lock_configuration,
      replication_configuration,
      server_side_encryption_configuration,
      versioning,
      website
    ]
  }
}

resource "aws_s3_bucket_public_access_block" "uploads" {
  bucket                  = aws_s3_bucket.uploads.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Keep CORS as you had before
resource "aws_s3_bucket_cors_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  cors_rule {
    allowed_methods = ["PUT", "GET", "HEAD"]
    allowed_origins = ["*"]
    allowed_headers = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3600
  }
}

############################
# IAM for Lambda
############################
resource "aws_iam_role" "lambda_role" {
  name = "${var.project_name}-lambda-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect    = "Allow",
      Principal = { Service = "lambda.amazonaws.com" },
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Keep the ORIGINAL Bedrock policy name to avoid EntityAlreadyExists
resource "aws_iam_policy" "bedrock_invoke_policy" {
  name        = "bedrock-llm-demo-bedrock-invoke"
  description = "Allow Lambda to invoke Bedrock models"
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect   = "Allow",
      Action   = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"],
      Resource = "*"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "attach_bedrock_invoke" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = aws_iam_policy.bedrock_invoke_policy.arn
}

# Keep the ORIGINAL S3 RW policy name and actions exactly (to avoid replacement)
resource "aws_iam_policy" "lambda_s3_rw" {
  name        = "bedrock-llm-demo-lambda-s3-rw"
  description = "Allow Lambda to read/write objects in the uploads bucket"
  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Action = [
        "s3:PutObject",
        "s3:GetObject",
        "s3:DeleteObject"
      ],
      Resource = "${aws_s3_bucket.uploads.arn}/*"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_s3_rw_attach" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = aws_iam_policy.lambda_s3_rw.arn
}

############################
# Lambda source (Python 3.12)
############################
resource "local_file" "lambda_handler_py" {
  filename = "lambda_src/handler.py"
  content  = <<PY
import json, os, base64, uuid, boto3

bedrock = boto3.client("bedrock-runtime", region_name=os.getenv("AWS_REGION"))
s3      = boto3.client("s3")

MODEL_ID = os.getenv("BEDROCK_MODEL_ID")
BUCKET   = os.getenv("BUCKET_NAME")
API_KEY  = os.getenv("API_KEY", "")

def _json_body(event):
    if event.get("isBase64Encoded"):
        return json.loads(base64.b64decode(event.get("body", "") or "{}"))
    return json.loads(event.get("body", "") or "{}")

def respond(status, payload):
    return {
        "statusCode": status,
        "headers": {"content-type": "application/json"},
        "body": json.dumps(payload),
    }

def lambda_handler(event, context):
    try:
        # --- simple header auth ---
        if API_KEY:
            headers = {str(k).lower(): v for k, v in (event.get("headers") or {}).items()}
            if headers.get("x-api-key") != API_KEY:
                return respond(401, {"error": "Unauthorized"})

        # Reconstruct route key for HTTP API v2
        route_key = (event.get("routeKey")
                     or f"{(event.get('requestContext') or {}).get('http', {}).get('method','')} {(event.get('rawPath') or '')}").strip()
        body = _json_body(event)

        # ---------- /presign ----------
        if route_key.upper().startswith("POST /PRESIGN"):
            if not BUCKET:
                return respond(500, {"error": "No BUCKET_NAME env set"})
            content_type = body.get("content_type") or "application/octet-stream"
            filename     = body.get("filename") or f"upload-{uuid.uuid4().hex}"
            key          = f"uploads/{filename}"

            put_url = s3.generate_presigned_url(
                ClientMethod="put_object",
                Params={"Bucket": BUCKET, "Key": key, "ContentType": content_type},
                ExpiresIn=900,  # 15 minutes
                HttpMethod="PUT",
            )
            return respond(200, {"bucket": BUCKET, "key": key, "put_url": put_url})

        # ---------- /invoke ----------
        prompt      = body.get("prompt") or "Say hello in one sentence."
        max_tokens  = int(body.get("max_tokens", 256))
        temperature = float(body.get("temperature", 0.2))

        request = {
            "anthropic_version": "bedrock-2023-05-31",
            "max_tokens": max_tokens,
            "temperature": temperature,
            "messages": [
                {"role": "user", "content": [{"type": "text", "text": prompt}]}
            ]
        }

        resp    = bedrock.invoke_model(modelId=MODEL_ID, body=json.dumps(request))
        payload = json.loads(resp["body"].read())

        text = ""
        for block in payload.get("content", []):
            if block.get("type") == "text":
                text += block.get("text", "")

        return respond(200, {
            "model": MODEL_ID,
            "prompt": prompt,
            "completion": text,
            "usage": payload.get("usage", {}),
        })

    except Exception as e:
        return respond(500, {"error": str(e)})
PY
}

data "archive_file" "lambda_zip" {
  type        = "zip"
  source_dir  = "lambda_src"
  output_path = "lambda.zip"
  depends_on  = [local_file.lambda_handler_py]
}

resource "aws_lambda_function" "llm" {
  function_name    = "${var.project_name}-handler"
  role             = aws_iam_role.lambda_role.arn
  handler          = "handler.lambda_handler"
  runtime          = "python3.12"
  filename         = data.archive_file.lambda_zip.output_path
  source_code_hash = data.archive_file.lambda_zip.output_base64sha256
  timeout          = 30
  memory_size      = 512

  environment {
    variables = {
      BEDROCK_MODEL_ID = var.bedrock_model_id
      BUCKET_NAME      = aws_s3_bucket.uploads.bucket
      API_KEY          = var.api_key
    }
  }
}

resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/${aws_lambda_function.llm.function_name}"
  retention_in_days = 14
}

############################
# API Gateway HTTP API v2
############################
resource "aws_apigatewayv2_api" "http_api" {
  name          = "${var.project_name}-api"
  protocol_type = "HTTP"

  # add x-api-key so browsers can call it with your header
  cors_configuration {
    allow_origins = ["*"]
    allow_methods = ["POST", "OPTIONS"]
    allow_headers = ["content-type", "x-api-key"]
  }
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id                 = aws_apigatewayv2_api.http_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.llm.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "invoke_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "POST /invoke"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_apigatewayv2_route" "presign_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "POST /presign"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "$default"
  auto_deploy = true
}

resource "aws_lambda_permission" "apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.llm.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}

############################
# Outputs (trim trailing slash safely)
############################
locals {
  api_base = trimsuffix(aws_apigatewayv2_stage.default.invoke_url, "/")
}

output "api_invoke_url" {
  value       = local.api_base
  description = "Base URL for the HTTP API"
}

output "uploads_bucket" {
  value       = aws_s3_bucket.uploads.bucket
  description = "Uploads bucket name"
}

output "invoke_example" {
  value       = "curl -s -X POST ${local.api_base}/invoke -H 'content-type: application/json' -H 'x-api-key: REPLACE_ME' -d '{\"prompt\": \"Say hello\", \"max_tokens\": 128, \"temperature\": 0.2}'"
  description = "Example curl to /invoke"
}

output "presign_example" {
  value       = "curl -s -X POST ${local.api_base}/presign -H 'content-type: application/json' -H 'x-api-key: REPLACE_ME' -d '{\"filename\":\"notes.txt\",\"content_type\":\"text/plain\"}'"
  description = "Example curl to /presign"
}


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

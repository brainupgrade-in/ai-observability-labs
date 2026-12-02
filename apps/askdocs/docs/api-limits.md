# API limits

Every API key has a rate limit.
- Free: 60 requests per minute.
- Team: 600 requests per minute.
- Business: 3,000 requests per minute.

When you go over the limit, the API returns HTTP 429 with a Retry-After header. Wait that many seconds, then retry.
Use exponential backoff in scripts. Large exports should use the bulk export API, which is not rate limited.
You can create up to 10 API keys per project at Settings > API keys.

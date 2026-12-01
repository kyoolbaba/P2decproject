curl -X POST \
  https://api.coco.prod.toqan.ai/api/create_conversation \
  -H "X-Api-Key: $TOQAN_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"user_message":"Hello Forge, introduce yourself"}'

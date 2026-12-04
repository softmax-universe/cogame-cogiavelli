## Hosted calls must reach the native sidecar without provider credentials.
include "../src/cogiavelli/llm"

block:
  putEnv("COWORLD_LLM_ENDPOINT", "http://127.0.0.1:9100/")
  putEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
  putEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME", "http://retired.invalid")
  putEnv("ANTHROPIC_API_KEY", "local-key-must-not-be-used")
  let client = newLlmClient(GameConfig())
  for slot in 0 .. 1:
    let request = client.requestFor(Sim(), phPress, "rules", "private view", slot)
    doAssert request.url == "http://127.0.0.1:9100/v1/messages"
    doAssert request.headers["X-Coworld-Player-Slot"] == $slot
    let body = parseJson(request.body)
    doAssert body["model"].getStr() == "anthropic/claude-haiku-5.5"
    doAssert not body.hasKey("anthropic_version")
    doAssert body["output_config"]["format"]["type"].getStr() == "json_schema"
  echo "hosted sidecar routing and seat attribution passed"

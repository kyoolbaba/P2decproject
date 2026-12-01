mkdir -p "$HOME/.local/bin"

cat > "$HOME/.local/bin/toqan" <<'PY'
#!/usr/bin/env python3

import os
import json
import time
import getpass
import urllib.request

BASE = "https://api.coco.prod.toqan.ai/api"

KEY = os.getenv("TOQAN_API_KEY") or getpass.getpass(
    "Enter Toqan API key: "
)

def api(endpoint, data, method="POST"):
    request = urllib.request.Request(
        BASE + "/" + endpoint,
        data=json.dumps(data).encode(),
        headers={
            "X-Api-Key": KEY,
            "Content-Type": "application/json"
        },
        method=method
    )

    with urllib.request.urlopen(request, timeout=60) as r:
        return json.loads(r.read())

conversation_id = None

print("\nFORGE - Toqan CLI")
print("Type /exit to quit or /new to reset.\n")

while True:
    try:
        prompt = input("You > ").strip()

        if prompt == "/exit":
            break

        if prompt == "/new":
            conversation_id = None
            continue

        if not prompt:
            continue

        data = {"user_message": prompt}

        if conversation_id:
            data["conversation_id"] = conversation_id
            endpoint = "continue_conversation"
        else:
            endpoint = "create_conversation"

        result = api(endpoint, data)

        conversation_id = result["conversation_id"]
        request_id = result["request_id"]

        print("Forge is thinking...")

        for _ in range(150):
            answer = api("get_answer", {
                "conversation_id": conversation_id,
                "request_id": request_id
            }, method="GET")

            status = answer.get("status")

            if status == "finished":
                content = answer.get("answer", answer)
                print("\nForge >", content, "\n")
                break

            if status != "in_progress":
                print(answer)
                break

            time.sleep(2)
        else:
            print("Response polling timed out.")

    except (KeyboardInterrupt, EOFError):
        break
    except Exception as e:
        print("Error:", e)
PY

chmod +x "$HOME/.local/bin/toqan"
export PATH="$HOME/.local/bin:$PATH"

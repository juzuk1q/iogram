import json
import os
import re
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen


def build_message():
    build = os.environ.get("BUILD_NUMBER")
    if not build:
        build = int(os.environ["GITHUB_RUN_NUMBER"]) + int(Path("build_number_offset").read_text().strip())
    run_url = f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
    if os.environ["BUILD_RESULT"] != "success":
        return f"Сборка #{build} упала\n{run_url}"

    version = os.environ.get("RELEASE_VERSION") or json.loads(Path("versions.json").read_bytes())["app"]
    lines = [f"Сборка #{build} прошла", f"Версия {version}"]
    if release_url := os.environ.get("RELEASE_URL"):
        notes = json.loads(os.environ.get("RELEASE_CHANGES") or "[]")
        lines += [release_url, "", *(line[:250] for line in notes[:5])]
    else:
        status = "не удалась" if os.environ.get("RELEASE_RESULT") == "failure" else "пропущена"
        lines += [f"Публикация SideStore {status}.", run_url]
    return "\n".join(lines).strip()


def main():
    token = os.environ.get("TG_BOT_TOKEN")
    chat_id = os.environ.get("TG_CHAT_ID")
    if not token or not chat_id:
        print("Telegram notification skipped. TG_BOT_TOKEN and TG_CHAT_ID are required.")
        return 0
    if not re.fullmatch(r"[0-9]+:[A-Za-z0-9_-]+", token):
        print("::warning::Telegram bot token format is invalid.")
        return 1
    request = Request(f"https://api.telegram.org/bot{token}/sendMessage", method="POST",
                      headers={"Content-Type": "application/json"},
                      data=json.dumps({"chat_id": chat_id, "text": build_message()}).encode("utf-8"))
    try:
        with urlopen(request, timeout=15) as response:
            if json.load(response).get("ok") is True:
                return 0
    except (URLError, TimeoutError, ValueError):
        pass
    # Bot API errors can include the request URL or destination. Keep them out of CI logs.
    print("::warning::Telegram notification failed. Check bot credentials and access to the destination.")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())

import os

# Tests must never post to the real Discord channel. pytest loads this before any test module, and
# data.load_env uses setdefault, so this empty value wins over the webhook in .env; send_alert then skips.
os.environ["DISCORD_WEBHOOK_URL"] = ""

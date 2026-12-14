"""Create the first central super-admin interactively, once per Firebase project.

Run from backend/: FIREBASE_KEY_PATH=serviceAccountKey.json python bootstrap_superadmin.py
"""
import base64
import getpass
import hashlib
import os
import re
import secrets

import firebase_admin
from firebase_admin import auth, credentials, firestore


def main():
    key_path = os.getenv("FIREBASE_KEY_PATH", "serviceAccountKey.json")
    firebase_admin.initialize_app(credentials.Certificate(key_path))
    db = firestore.client()
    existing = list(db.collection("account_profiles").where("role", "==", "super_admin").limit(1).stream())
    if existing:
        raise SystemExit("A super-admin already exists. Bootstrap stopped.")

    username = input("Super-admin username: ").strip().lower()
    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{2,29}", username):
        raise SystemExit("Username must be 3–30 letters, numbers, dot, underscore or hyphen.")
    if db.collection("username_index").document(username).get().exists:
        raise SystemExit("That username is already in use.")
    password = getpass.getpass("Super-admin password (minimum 12 characters): ")
    confirm = getpass.getpass("Confirm password: ")
    if password != confirm or len(password) < 12:
        raise SystemExit("Passwords must match and be at least 12 characters.")

    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 310_000)
    fb_user = auth.create_user()
    index_ref = db.collection("username_index").document(username)
    try:
        db.collection("account_credentials").document(fb_user.uid).set({
            "username": username, "salt": base64.b64encode(salt).decode(),
            "password_hash": base64.b64encode(digest).decode(), "hash_rounds": 310_000, "active": True,
        })
        db.collection("account_profiles").document(fb_user.uid).set({
            "username": username, "role": "super_admin", "district": None, "active": True,
        })
        index_ref.create({"uid": fb_user.uid})
        auth.set_custom_user_claims(fb_user.uid, {"role": "super_admin"})
    except Exception:
        db.collection("account_credentials").document(fb_user.uid).delete()
        db.collection("account_profiles").document(fb_user.uid).delete()
        if index_ref.get().exists and index_ref.get().to_dict().get("uid") == fb_user.uid:
            index_ref.delete()
        auth.delete_user(fb_user.uid)
        raise
    print(f"Created central super-admin '{username}'. Keep the password private.")


if __name__ == "__main__":
    main()

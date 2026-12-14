"""Usage:
  python make_user.py ravi@example.com driver Idukki van "Ravi K" 98xxxxxx21     (vehicle: bike, auto, van, truck, boat)
Creates/updates a driver role. Volunteer and admin accounts are username-based
and must be created through the super-admin/district-admin workflow.
Everyone else (including people who tap "Continue as donor") can only view alerts and donate."""
import sys
import firebase_admin
from firebase_admin import auth, credentials, firestore

firebase_admin.initialize_app(credentials.Certificate("serviceAccountKey.json"))
email, role = sys.argv[1], sys.argv[2]
if role in ("volunteer", "admin", "super_admin"):
    raise SystemExit("Volunteer/admin accounts now use the username flow. Bootstrap the super-admin, then create accounts in the app.")
user = auth.get_user_by_email(email)
claims = {"role": role}
if role in ("admin", "driver"):
    claims["district"] = sys.argv[3]
auth.set_custom_user_claims(user.uid, claims)
if role == "driver":
    firestore.client().collection("drivers").document(user.uid).set({
        "district": sys.argv[3], "vehicle": sys.argv[4], "name": sys.argv[5],
        "phone": sys.argv[6] if len(sys.argv) > 6 else "", "status": "offline"}, merge=True)
print(f"{email} is now: {claims}")

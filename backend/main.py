"""BeaconFlow API: FastAPI + Firebase (Auth, Firestore) + Open-Meteo weather."""
import asyncio, contextlib, hashlib, hmac, json, math, os, re, secrets, threading, time
import base64
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import firebase_admin
import httpx
import razorpay
from fastapi import Depends, FastAPI, Header, HTTPException, Request
from firebase_admin import auth, credentials, firestore, messaging
from pydantic import BaseModel, Field

firebase_admin.initialize_app(credentials.Certificate(os.environ["FIREBASE_KEY_PATH"]))
db = firestore.client()
rzp = (razorpay.Client(auth=(os.environ["RAZORPAY_KEY_ID"], os.environ["RAZORPAY_KEY_SECRET"]))
       if os.getenv("RAZORPAY_KEY_ID") else None)


@contextlib.asynccontextmanager
async def lifespan(_):
    """Checks official alerts every 15 minutes and messages district admins."""
    async def loop():
        await asyncio.to_thread(load_ai)
        while True:
            try:
                await asyncio.to_thread(lambda: (check_alerts(), check_stock(), save_all_priorities()))
            except Exception as e:
                print("alert check failed:", e)
            await asyncio.sleep(900)
    async def retry():
        while True:
            try:
                await asyncio.to_thread(retry_assignments)
            except Exception as e:
                print("driver retry failed:", e)
            await asyncio.sleep(60)
    tasks = [asyncio.create_task(loop()), asyncio.create_task(retry())]
    yield
    for t in tasks:
        t.cancel()


app = FastAPI(title="BeaconFlow API", lifespan=lifespan)

PLACES = {
    "Thiruvananthapuram": (8.5241, 76.9366, ["Neyyattinkara", "Attingal", "Varkala", "Nedumangad"]),
    "Kollam": (8.8932, 76.6141, ["Karunagappally", "Kottarakkara", "Punalur", "Chavara"]),
    "Pathanamthitta": (9.2648, 76.7870, ["Adoor", "Thiruvalla", "Ranni", "Konni"]),
    "Alappuzha": (9.4981, 76.3388, ["Kuttanad", "Chengannur", "Cherthala", "Haripad"]),
    "Kottayam": (9.5916, 76.5222, ["Changanassery", "Vaikom", "Pala", "Ettumanoor"]),
    "Idukki": (9.8494, 76.9720, ["Munnar", "Thodupuzha", "Kattappana", "Peermade"]),
    "Ernakulam": (9.9816, 76.2999, ["Aluva", "Muvattupuzha", "Paravur", "Kothamangalam"]),
    "Thrissur": (10.5276, 76.2144, ["Chalakudy", "Kodungallur", "Irinjalakuda", "Wadakkanchery"]),
    "Palakkad": (10.7867, 76.6548, ["Ottapalam", "Chittur", "Mannarkkad", "Alathur"]),
    "Malappuram": (11.0510, 76.0711, ["Nilambur", "Tirur", "Perinthalmanna", "Manjeri"]),
    "Kozhikode": (11.2588, 75.7804, ["Vadakara", "Koyilandy", "Thamarassery", "Feroke"]),
    "Wayanad": (11.6854, 76.1320, ["Kalpetta", "Mananthavady", "Sulthan Bathery", "Meppadi"]),
    "Kannur": (11.8745, 75.3704, ["Thalassery", "Iritty", "Payyannur", "Taliparamba"]),
    "Kasaragod": (12.4996, 74.9869, ["Kanhangad", "Uppala", "Nileshwar", "Manjeshwar"]),
}
SUPPLIES = ["food", "water", "medicine", "clothing", "blankets", "baby_food", "sanitary"]
SPEED = [12, 22, 40]  # km/h for road: 0 blocked (boat/alternate), 1 difficult, 2 open


# Username/password accounts are managed only by trusted backend code. Firebase
# Auth issues the ID token used by the app; password hashes never leave this API.
_login_attempts: dict[str, list[float]] = {}
_PBKDF2_ROUNDS = 310_000


def _username(value: str) -> str:
    value = value.strip().lower()
    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{2,29}", value):
        raise HTTPException(400, "Username must be 3–30 characters: letters, numbers, dot, underscore or hyphen")
    return value


def _password_hash(password: str) -> tuple[str, str]:
    if len(password) < 8 or len(password) > 128:
        raise HTTPException(400, "Password must be 8–128 characters")
    salt = secrets.token_bytes(16)
    value = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, _PBKDF2_ROUNDS)
    return base64.b64encode(salt).decode(), base64.b64encode(value).decode()


def _create_managed_account(username: str, password: str, role: str, district: str | None, camp_id: str | None = None):
    username = _username(username)
    index_ref = db.collection("username_index").document(username)
    if index_ref.get().exists:
        raise HTTPException(409, "That username is already in use")
    salt, digest = _password_hash(password)
    fb_user = auth.create_user()
    now = datetime.now(timezone.utc)
    try:
        db.collection("account_credentials").document(fb_user.uid).set({
            "username": username, "salt": salt, "password_hash": digest,
            "hash_rounds": _PBKDF2_ROUNDS, "active": True,
        })
        db.collection("account_profiles").document(fb_user.uid).set({
            "username": username, "role": role, "district": district, "camp_id": camp_id,
            "active": True, "created_at": now,
        })
        # create(), unlike set(), preserves uniqueness if two admins submit the
        # same username at nearly the same time.
        index_ref.create({"uid": fb_user.uid})
        auth.set_custom_user_claims(fb_user.uid, {"role": role,
            **({"district": district} if district else {}), **({"camp_id": camp_id} if camp_id else {})})
    except Exception:
        db.collection("account_credentials").document(fb_user.uid).delete()
        db.collection("account_profiles").document(fb_user.uid).delete()
        if index_ref.get().exists and index_ref.get().to_dict().get("uid") == fb_user.uid:
            index_ref.delete()
        auth.delete_user(fb_user.uid)
        raise
    return {"uid": fb_user.uid, "username": username, "role": role, "district": district}


class UsernameLogin(BaseModel):
    username: str = Field(min_length=3, max_length=30)
    password: str = Field(min_length=1, max_length=128)


@app.post("/auth/login")
def username_login(b: UsernameLogin):
    username = b.username.strip().lower()
    now = time.time()
    history = [t for t in _login_attempts.get(username, []) if now - t < 300]
    if len(history) >= 10:
        raise HTTPException(429, "Too many sign-in attempts. Wait five minutes and try again")
    history.append(now)
    _login_attempts[username] = history
    try:
        index = db.collection("username_index").document(username).get()
        if not index.exists:
            raise ValueError("invalid")
        uid = index.to_dict()["uid"]
        credential = db.collection("account_credentials").document(uid).get()
        profile_doc = db.collection("account_profiles").document(uid).get()
        if not credential.exists or not profile_doc.exists:
            raise ValueError("invalid")
        row, profile = credential.to_dict(), profile_doc.to_dict()
        if not row.get("active") or not profile.get("active"):
            raise ValueError("invalid")
        actual = hashlib.pbkdf2_hmac("sha256", b.password.encode(), base64.b64decode(row["salt"]), int(row["hash_rounds"]))
        if not hmac.compare_digest(base64.b64encode(actual).decode(), row["password_hash"]):
            raise ValueError("invalid")
        claims = {"role": profile["role"]}
        if profile.get("district"):
            claims["district"] = profile["district"]
        if profile.get("camp_id"):
            claims["camp_id"] = profile["camp_id"]
        return {"custom_token": auth.create_custom_token(uid, claims).decode("utf-8")}
    except HTTPException:
        raise
    except Exception:
        raise HTTPException(401, "Invalid username or password")


class DriverSignup(BaseModel):
    email: str = Field(min_length=5, max_length=254, pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
    password: str = Field(min_length=8, max_length=128)
    district: str
    name: str = Field(min_length=2, max_length=60)
    phone: str = Field(pattern=r"^\+?[0-9]{10,13}$")
    vehicle: str


_signup_attempts: dict[str, list[float]] = {}


@app.post("/auth/driver-signup", status_code=201)
def driver_signup(b: DriverSignup, request: Request):
    """Drivers register themselves for one district. They can take orders once that district's admin approves them."""
    if b.district not in PLACES:
        raise HTTPException(400, "Choose a valid district")
    if b.vehicle not in VEHICLE:
        raise HTTPException(400, "Choose a valid vehicle")
    ip, now = request.client.host if request.client else "", time.time()
    recent = [t for t in _signup_attempts.get(ip, []) if now - t < 3600]
    if len(recent) >= 10:
        raise HTTPException(429, "Too many sign-ups from this connection. Try again later")
    _signup_attempts[ip] = recent + [now]
    name = b.name.strip()
    if len(name) < 2:
        raise HTTPException(400, "Enter your name")
    try:
        fb_user = auth.create_user(email=b.email.strip().lower(), password=b.password, display_name=name)
    except auth.EmailAlreadyExistsError:
        raise HTTPException(409, "An account with this email already exists. Please sign in")
    except ValueError:
        raise HTTPException(400, "Enter a valid email and password")
    try:
        db.collection("drivers").document(fb_user.uid).set({
            "district": b.district, "vehicle": b.vehicle, "name": name, "phone": b.phone,
            "status": "offline", "approval": "pending", "created": datetime.now(timezone.utc)})
        auth.set_custom_user_claims(fb_user.uid, {"role": "driver", "district": b.district})
    except Exception:
        db.collection("drivers").document(fb_user.uid).delete()
        auth.delete_user(fb_user.uid)
        raise
    db.collection("audit_log").add({"kind": "driver_signed_up", "actor": fb_user.uid, "district": b.district,
                                    "created": datetime.now(timezone.utc)})
    return {"ok": True, "district": b.district}


def user(authorization: str = Header(default="")):
    if os.getenv("DEV_NO_AUTH") == "1":
        return {"uid": "dev"}
    try:
        decoded = auth.verify_id_token(authorization.removeprefix("Bearer "))
        profile = db.collection("account_profiles").document(decoded["uid"]).get()
        if profile.exists and not profile.to_dict().get("active", True):
            raise HTTPException(403, "This account has been disabled")
        return decoded
    except HTTPException:
        raise
    except Exception:
        raise HTTPException(401, "Please sign in again")


def super_admin(u=Depends(user)):
    if u.get("role") != "super_admin":
        raise HTTPException(403, "Central super-admin access required")
    return u


def district_admin(u=Depends(user)):
    if u.get("role") != "admin" or u.get("district") not in PLACES:
        raise HTTPException(403, "District admin access required")
    return u


class ManagedAccount(BaseModel):
    username: str = Field(min_length=3, max_length=30)
    password: str = Field(min_length=8, max_length=128)
    district: str | None = None
    camp_id: str | None = None


@app.post("/super-admin/district-admins", status_code=201)
def create_district_admin(b: ManagedAccount, u=Depends(super_admin)):
    if not b.district or b.district not in PLACES:
        raise HTTPException(400, "Choose a valid district")
    result = _create_managed_account(b.username, b.password, "admin", b.district)
    db.collection("audit_log").add({"kind": "district_admin_created", "actor": u["uid"], "target": result["uid"],
                                    "district": b.district, "created": datetime.now(timezone.utc)})
    return result


@app.get("/super-admin/district-admins")
def list_district_admins(_=Depends(super_admin)):
    docs = db.collection("account_profiles").where("role", "==", "admin").stream()
    return [{"uid": d.id, **{k: v for k, v in d.to_dict().items() if k != "created_at"}} for d in docs]


@app.post("/admin/volunteers", status_code=201)
def create_volunteer(b: ManagedAccount, u=Depends(district_admin)):
    camp_id = b.camp_id or ""
    camp = db.collection("camps").document(camp_id).get()
    if not camp.exists or camp.to_dict().get("district") != u["district"]:
        raise HTTPException(400, "Choose a camp in your district")
    result = _create_managed_account(b.username, b.password, "volunteer", u["district"], camp_id)
    db.collection("audit_log").add({"kind": "volunteer_created", "actor": u["uid"], "target": result["uid"],
                                    "district": u["district"], "created": datetime.now(timezone.utc)})
    return result


@app.get("/admin/camps")
def district_camps(u=Depends(district_admin)):
    docs = db.collection("camps").where("district", "==", u["district"]).stream()
    return [{"id": d.id, "name": d.to_dict().get("name", d.id)} for d in docs]


@app.get("/admin/volunteers")
def list_volunteers(u=Depends(district_admin)):
    docs = db.collection("account_profiles").where("district", "==", u["district"]).where("role", "==", "volunteer").stream()
    return [{"uid": d.id, **{k: v for k, v in d.to_dict().items() if k != "created_at"}} for d in docs]


class AccountStatus(BaseModel):
    active: bool


@app.patch("/admin/volunteers/{uid}")
def set_volunteer_status(uid: str, b: AccountStatus, u=Depends(district_admin)):
    ref = db.collection("account_profiles").document(uid)
    snap = ref.get()
    profile = snap.to_dict() if snap.exists else None
    if not profile or profile.get("role") != "volunteer" or profile.get("district") != u["district"]:
        raise HTTPException(404, "Volunteer not found in your district")
    db.collection("account_profiles").document(uid).update({"active": b.active})
    db.collection("account_credentials").document(uid).update({"active": b.active})
    db.collection("audit_log").add({"kind": "volunteer_status_changed", "actor": u["uid"], "target": uid,
                                    "district": u["district"], "active": b.active, "created": datetime.now(timezone.utc)})
    return {"ok": True}


def driver_approval(d: dict) -> str:
    """pending, approved or blocked. Drivers added with make_user.py have no value and count as approved."""
    return d.get("approval", "approved")


@app.get("/admin/drivers")
def list_drivers(u=Depends(district_admin)):
    rows = []
    for x in db.collection("drivers").where("district", "==", u["district"]).stream():
        d = x.to_dict()
        rows.append({"uid": x.id, "name": d.get("name", ""), "phone": d.get("phone", ""), "vehicle": d.get("vehicle", ""),
                     "on_duty": d.get("status") == "available", "approval": driver_approval(d), "created": d.get("created")})
    order = {"pending": 0, "approved": 1, "blocked": 2}
    return sorted(rows, key=lambda r: (order.get(r["approval"], 3), r["name"].lower()))


class DriverApproval(BaseModel):
    approved: bool


@app.patch("/admin/drivers/{uid}")
def set_driver_approval(uid: str, b: DriverApproval, u=Depends(district_admin)):
    ref = db.collection("drivers").document(uid)
    snap = ref.get()
    if not snap.exists or snap.to_dict().get("district") != u["district"]:
        raise HTTPException(404, "Driver not found in your district")
    now = datetime.now(timezone.utc)
    ref.update({"approval": "approved"} if b.approved else {"approval": "blocked", "status": "offline"})
    if not b.approved:
        # Orders not collected yet go back to the other drivers. A delivery already on the road can still be finished.
        @firestore.transactional
        def _release(transaction, ship):
            cur = ship.get(transaction=transaction).to_dict()
            if cur.get("driver_id") != uid or cur.get("status") not in ("assigned", "accepted"):
                return False
            transaction.update(ship, {"status": "waiting_driver", "driver_id": "", "driver_name": "", "opened_at": now})
            return True
        for x in db.collection("shipments").where("driver_id", "==", uid).stream():
            if x.to_dict().get("status") in ("assigned", "accepted") and _release(db.transaction(), x.reference):
                notify_drivers(x.id)
    db.collection("audit_log").add({"kind": "driver_approved" if b.approved else "driver_blocked", "actor": u["uid"],
                                    "target": uid, "district": u["district"], "created": now})
    return {"ok": True}


# ---- Camps and depots, managed by the district admin ----
MAX_CAMPS = 3  # camps allowed in one district


def _check_spot(district, lat, lon):
    if km(lat, lon, *PLACES[district][:2]) > 120:
        raise HTTPException(400, f"That place is too far from {district}")


def _own(kind, doc_id, u):
    ref = db.collection(kind).document(doc_id)
    snap = ref.get()
    if not snap.exists or snap.to_dict().get("district") != u["district"]:
        raise HTTPException(404, "Not found in your district")
    return ref, snap.to_dict()


def _audit_place(kind, u, doc_id):
    db.collection("audit_log").add({"kind": kind, "actor": u["uid"], "target": doc_id, "district": u["district"],
                                    "created": datetime.now(timezone.utc)})


@app.get("/admin/places")
def admin_places(u=Depends(district_admin)):
    def rows(kind, fields):
        found = [(x.id, x.to_dict()) for x in db.collection(kind).where("district", "==", u["district"]).stream()]
        return sorted([{"id": i, "sample": d.get("sample", False), **{k: d.get(k) for k in fields}} for i, d in found],
                      key=lambda r: r["name"])
    return {"center": PLACES[u["district"]][:2], "max_camps": MAX_CAMPS,
            "camps": rows("camps", ("name", "lat", "lon", "population", "days_left", "road")),
            "depots": rows("depots", ("name", "lat", "lon", "stock"))}


class CampIn(BaseModel):
    name: str = Field(min_length=3, max_length=80)
    lat: float = Field(ge=-90, le=90)
    lon: float = Field(ge=-180, le=180)
    population: int = Field(ge=1, le=1000000)
    days_left: float = Field(ge=0, le=365)
    road: int = Field(ge=0, le=2)


@app.post("/admin/camps", status_code=201)
def add_camp(b: CampIn, u=Depends(district_admin)):
    _check_spot(u["district"], b.lat, b.lon)
    if len(list(db.collection("camps").where("district", "==", u["district"]).stream())) >= MAX_CAMPS:
        raise HTTPException(409, f"A district can have up to {MAX_CAMPS} camps. Edit or remove one first")
    ref = db.collection("camps").document()
    now = datetime.now(timezone.utc)
    ref.create({**b.model_dump(), "name": b.name.strip(), "district": u["district"], "stock": {k: 0 for k in SUPPLIES},
                "last_resupply": now, "updated_ts": time.time()})
    _audit_place("camp_added", u, ref.id)
    return {"id": ref.id}


@app.put("/admin/camps/{cid}")
def edit_camp(cid: str, b: CampIn, u=Depends(district_admin)):
    ref, _ = _own("camps", cid, u)
    _check_spot(u["district"], b.lat, b.lon)
    ref.update({**b.model_dump(), "name": b.name.strip(), "sample": False, "updated_ts": time.time()})
    _audit_place("camp_edited", u, cid)
    return {"ok": True}


@app.delete("/admin/camps/{cid}")
def remove_camp(cid: str, u=Depends(district_admin)):
    ref, _ = _own("camps", cid, u)
    if db.collection("shipments").where("camp_id", "==", cid).where("status", "in", ACTIVE).limit(1).get():
        raise HTTPException(409, "A delivery to this camp is still under way")
    if db.collection("shipments").where("depot_id", "==", cid).where("status", "in", ACTIVE).limit(1).get():
        raise HTTPException(409, "Supplies this camp is lending are still under way")
    if any(x.to_dict().get("active") for x in db.collection("account_profiles").where("camp_id", "==", cid).stream()):
        raise HTTPException(409, "Volunteers are still assigned to this camp. Disable their accounts first")
    ref.delete()
    db.collection("priority_scores").document(cid).delete()
    _audit_place("camp_removed", u, cid)
    return {"ok": True}


class DepotIn(BaseModel):
    name: str = Field(min_length=3, max_length=80)
    lat: float = Field(ge=-90, le=90)
    lon: float = Field(ge=-180, le=180)
    stock: dict[str, int] = Field(default_factory=dict, max_length=20)  # when editing: only the items that changed


def _check_stock_values(stock):
    if any(k not in SUPPLIES or not 0 <= v <= 10000000 for k, v in stock.items()):
        raise HTTPException(400, "Supply names or quantities are invalid")


@app.post("/admin/depots", status_code=201)
def add_depot(b: DepotIn, u=Depends(district_admin)):
    _check_spot(u["district"], b.lat, b.lon)
    _check_stock_values(b.stock)
    ref = db.collection("depots").document()
    ref.create({"district": u["district"], "name": b.name.strip(), "lat": b.lat, "lon": b.lon,
                "stock": {k: b.stock.get(k, 0) for k in SUPPLIES}})
    _audit_place("depot_added", u, ref.id)
    return {"id": ref.id}


@app.put("/admin/depots/{did}")
def edit_depot(did: str, b: DepotIn, u=Depends(district_admin)):
    ref, _ = _own("depots", did, u)
    _check_spot(u["district"], b.lat, b.lon)
    _check_stock_values(b.stock)

    @firestore.transactional
    def _edit(transaction):
        have = ref.get(transaction=transaction).to_dict().get("stock") or {}
        transaction.update(ref, {"name": b.name.strip(), "lat": b.lat, "lon": b.lon, "sample": False,
                                 **{f"stock.{k}": v for k, v in b.stock.items()}})
        log_stock(transaction, "correction", u["district"], b.name.strip(), did,
                  {k: v - have.get(k, 0) for k, v in b.stock.items()}, "Corrected by the admin", actor=u["uid"])
    _edit(db.transaction())
    _audit_place("depot_edited", u, did)
    return {"ok": True}


@app.delete("/admin/depots/{did}")
def remove_depot(did: str, u=Depends(district_admin)):
    ref, _ = _own("depots", did, u)
    if len(list(db.collection("depots").where("district", "==", u["district"]).stream())) < 2:
        raise HTTPException(409, "A district needs at least one depot")
    if db.collection("shipments").where("depot_id", "==", did).where("status", "in", ACTIVE).limit(1).get():
        raise HTTPException(409, "A delivery from this depot is still under way")
    ref.delete()
    _audit_place("depot_removed", u, did)
    return {"ok": True}


class Incoming(BaseModel):
    client_id: str = Field(min_length=8, max_length=100, pattern=r"^[A-Za-z0-9_-]+$")  # a repeated send is counted once
    items: dict[str, int] = Field(min_length=1, max_length=20)
    source: str = Field(default="", max_length=80)  # who sent it


@app.post("/admin/depots/{did}/incoming")
def add_incoming(did: str, b: Incoming, u=Depends(district_admin)):
    """Supplies that arrived at a depot: added to its stock and to the inventory record."""
    ref, _ = _own("depots", did, u)
    _check_items(b.items)
    log_ref = db.collection("inventory_log").document(f"in-{did}-{b.client_id}")

    @firestore.transactional
    def _add(transaction):
        seen, depot = log_ref.get(transaction=transaction), ref.get(transaction=transaction).to_dict()
        if seen.exists:
            return
        have = depot.get("stock") or {}
        transaction.update(ref, {f"stock.{k}": have.get(k, 0) + v for k, v in b.items.items()})
        transaction.set(log_ref, {"kind": "incoming", "district": u["district"], "place": depot["name"], "place_id": did, "items": b.items,
                                  "source": b.source.strip() or "Not stated", "ref": "", "actor": u["uid"], "created": datetime.now(timezone.utc)})
    _add(db.transaction())
    return {"ok": True}


def volunteer(u=Depends(user)):
    """Ordering supplies, camp data and tracking are for relief volunteers (and admins) only."""
    if os.getenv("DEV_NO_AUTH") == "1" or u.get("role") in ("volunteer", "admin", "super_admin"):
        return u
    raise HTTPException(403, "Relief volunteers only")


def require_district(u: dict, district: str):
    if u.get("role") in ("volunteer", "admin") and u.get("district") != district:
        raise HTTPException(403, "This account is limited to its assigned district")


def require_camp(u: dict, camp_id: str):
    if u.get("role") == "volunteer" and u.get("camp_id") != camp_id:
        raise HTTPException(403, "This volunteer account is limited to its assigned camp")


def km(a, b, c, d):
    p = math.pi / 180
    x = math.sin((c - a) * p / 2) ** 2 + math.cos(a * p) * math.cos(c * p) * math.sin((d - b) * p / 2) ** 2
    return 12742 * math.asin(math.sqrt(x))


# Road routes come from an OSRM server (no key). The public one is for light use: set ROUTER_URL to your own when you grow.
ROUTER_URL = os.getenv("ROUTER_URL", "https://router.project-osrm.org")
ROAD_DELAY = {0: 1, 1: 1.5, 2: 1.1}  # how much slower relief traffic is than the router expects, by road condition
_routes: dict = {}
_router_retry_at = 0.0


def road_route(*points):
    """Road distance (km), driving time (minutes) and line through (lat, lon) points. None if no route can be found."""
    global _router_retry_at
    key = tuple((round(a, 3), round(b, 3)) for a, b in points)  # about 100 m: a parked driver causes no new requests
    hit = _routes.get(key)
    if hit and time.time() - hit[0] < 3600:
        return hit[1]
    if time.time() < _router_retry_at:
        return None
    try:
        r = httpx.get(f"{ROUTER_URL}/route/v1/driving/" + ";".join(f"{b},{a}" for a, b in key), timeout=4,
                      params={"overview": "simplified", "geometries": "geojson"}, headers={"User-Agent": "relief-delivery-app/1.0"})
        data = r.json()
        if data.get("code") in ("NoRoute", "NoSegment"):
            out = None
        else:
            r.raise_for_status()
            best = data["routes"][0]
            out = {"km": round(best["distance"] / 1000, 1), "minutes": best["duration"] / 60,
                   "line": [[b, a] for a, b in best["geometry"]["coordinates"]]}
    except Exception as e:
        print("road routing failed:", type(e).__name__)
        _router_retry_at = time.time() + 60  # use straight-line estimates for a minute, then try again
        return None
    if len(_routes) > 2000:
        _routes.clear()
    _routes[key] = (time.time(), out)
    return out


def trip(road, *points):
    """Distance and time along the roads, or an estimate from straight lines (blocked roads go by boat)."""
    found = road_route(*points) if road != 0 else None
    if found:
        return {"km": found["km"], "minutes": max(1, math.ceil(found["minutes"] * ROAD_DELAY[road])), "line": found["line"], "by_road": True}
    far = sum(km(*a, *b) for a, b in zip(points, points[1:])) * 1.4  # roads are about 1.4 times the straight line
    return {"km": round(far, 1), "minutes": max(1, math.ceil(far / SPEED[road] * 60)), "line": [list(p) for p in points], "by_road": False}


def urgency_parts(c):
    """The four factors of the urgency score: points given, the most possible, and the reason in words."""
    hrs = (datetime.now(timezone.utc) - c["last_resupply"]).total_seconds() / 3600
    return hrs, [
        {"factor": "supplies", "points": 40 * max(0, 1 - c["days_left"] / 5), "max": 40, "why": f"{c['days_left']:g} days of supplies left"},
        {"factor": "population", "points": 20 * min(1, c["population"] / 800), "max": 20, "why": f"{c['population']} people"},
        {"factor": "road", "points": [20, 10, 0][c["road"]], "max": 20, "why": ["Road blocked", "Road difficult", "Road open"][c["road"]]},
        {"factor": "resupply", "points": 20 * min(1, hrs / 48), "max": 20, "why": f"{round(hrs)} hours since last resupply"}]


def urgency(c):
    hrs, parts = urgency_parts(c)
    s = round(sum(p["points"] for p in parts))
    return s, ("Critical" if s >= 60 else "Urgent" if s >= 40 else "Stable"), round(hrs)


def shortages(c):
    """What the camp needs to cover one more day for everyone, after counting the stock it has."""
    stock = c.get("stock") or {}
    if urgency(c)[1] == "Stable" and not c.get("stock_ts") and not any(stock.values()):
        return {}  # well supplied by its own report, and nobody has counted its stock yet
    gap = {k: math.ceil(f(c["population"])) - stock.get(k, 0) for k, f in NEED.items()}
    return {k: v for k, v in gap.items() if v > 0}


def camp_out(doc):
    c = doc.to_dict()
    s, status, hrs = urgency(c)
    out = {k: v for k, v in c.items() if k not in ("last_resupply", "updated_ts", "stock_ts")}
    parts = [{**p, "points": round(p["points"], 1)} for p in urgency_parts(c)[1]]
    return {**out, "id": doc.id, "score": s, "status": status, "hours_since_resupply": hrs, "reasons": parts, "short": shortages(c)}


_saved_scores: dict = {}


def save_priority(doc):
    """Keep the latest urgency score of each camp in the priority_scores collection (written only when it changes)."""
    try:  # the change that led here is already saved: never report it as failed because of this copy
        c = camp_out(doc)
        if _saved_scores.get(doc.id) == (c["score"], c["status"]):
            return
        db.collection("priority_scores").document(doc.id).set({
            "camp_id": doc.id, "camp_name": c["name"], "district": c["district"], "score": c["score"], "status": c["status"],
            "factors": {p["factor"]: p["points"] for p in c["reasons"]}, "updated": datetime.now(timezone.utc)})
        _saved_scores[doc.id] = (c["score"], c["status"])
    except Exception as e:
        print("priority score not saved:", type(e).__name__)


def save_all_priorities():
    for doc in db.collection("camps").stream():
        save_priority(doc)


def log_stock(transaction, kind, district, place, place_id, items, source="", ref="", actor=""):
    """One line in the inventory record, written together with the stock change it describes.
    kind: incoming | dispatched | delivered | donation | count | correction"""
    items = {k: v for k, v in items.items() if v}
    if items:
        transaction.set(db.collection("inventory_log").document(), {
            "kind": kind, "district": district, "place": place, "place_id": place_id, "items": items, "source": source,
            "ref": ref, "actor": actor, "created": datetime.now(timezone.utc)})


@app.get("/districts")
def districts(_=Depends(user)):
    return [{"name": n, "lat": v[0], "lon": v[1]} for n, v in PLACES.items()]


@app.get("/districts/{d}/camps")
def camps(d: str, _=Depends(volunteer)):
    require_district(_, d)
    out = [camp_out(x) for x in db.collection("camps").where("district", "==", d).stream()]
    if _.get("role") == "volunteer":
        out = [c for c in out if c.get("id") == _.get("camp_id")]
    return sorted(out, key=lambda c: -c["score"])


class CampUpdate(BaseModel):
    population: int | None = Field(default=None, ge=1, le=1000000)
    days_left: float | None = Field(default=None, ge=0, le=365)
    road: int | None = Field(default=None, ge=0, le=2)
    hours_since_resupply: float | None = Field(default=None, ge=0, le=8760)
    stock: dict[str, int] | None = Field(default=None, max_length=20)  # counted at the camp: only the items that changed
    client_ts: float | None = Field(default=None, ge=0)  # when the volunteer made the change (offline sync)


@app.patch("/camps/{cid}")
def update_camp(cid: str, b: CampUpdate, _=Depends(volunteer)):
    ref = db.collection("camps").document(cid)
    if b.stock:
        _check_stock_values(b.stock)
    ts = b.client_ts or time.time()
    now = datetime.now(timezone.utc)

    @firestore.transactional
    def _update(transaction):
        snap = ref.get(transaction=transaction)
        if not snap.exists:
            raise HTTPException(404, "Camp not found")
        camp = snap.to_dict()
        require_district(_, camp.get("district", ""))
        require_camp(_, cid)
        if camp.get("updated_ts", 0) > ts:
            return None, False  # last write wins
        upd = {"updated_ts": ts}
        if b.population is not None: upd["population"] = b.population
        if b.days_left is not None: upd["days_left"] = max(0, b.days_left)
        if b.road in (0, 1, 2): upd["road"] = b.road
        if b.hours_since_resupply is not None:
            upd["last_resupply"] = now - timedelta(hours=max(0, b.hours_since_resupply))
        # A count made before supplies arrived (and sent later, offline) would wipe out those supplies.
        old_count = bool(b.stock) and camp.get("stock_ts", 0) > ts
        if b.stock and not old_count:
            have = camp.get("stock") or {}
            upd.update({f"stock.{k}": v for k, v in b.stock.items()})
            upd["stock_ts"] = ts
            log_stock(transaction, "count", camp["district"], camp["name"], cid,
                      {k: v - have.get(k, 0) for k, v in b.stock.items()}, "Counted at the camp", actor=_.get("uid", "dev"))
        transaction.update(ref, upd)
        return upd, old_count
    upd, old_count = _update(db.transaction())
    if upd is None:
        return {"ok": True, "ignored": "a newer update already exists"}
    db.collection("audit_log").add({"kind": "camp_updated", "camp_id": cid, "actor": _.get("uid", "dev"),
                                     "changes": upd, "created": now})
    save_priority(ref.get())
    return {"ok": True, **({"ignored": "stock count is older than the last delivery"} if old_count else {})}


# ---- ALERTS START
SACHET_RSS = "https://sachet.ndma.gov.in/cap_public_website/rss/rss_kerala.xml"
RANK = {"Green": 0, "Yellow": 1, "Orange": 2, "Red": 3}
SEVERITY = {"Minor": "Green", "Moderate": "Yellow", "Severe": "Orange", "Extreme": "Red"}
IST = ZoneInfo("Asia/Kolkata")


def _t(x):
    try:
        t = datetime.fromisoformat(x.replace("Z", "+00:00"))
        return t if t.tzinfo else t.replace(tzinfo=IST)
    except Exception:
        return None


_off = (0.0, {})
_off_success_at: datetime | None = None
_off_lock = threading.Lock()
_cap: dict = {}  # alert link -> its XML (a published alert does not change)


def _cap_file(url):
    if url not in _cap:
        try:
            _cap[url] = httpx.get(url, timeout=5).raise_for_status().content
        except Exception as e:
            print("one alert could not be read:", type(e).__name__)
    return _cap.get(url)


def official_alerts():
    with _off_lock:  # several pages can ask at once: read the feed only once
        return _official_alerts()


def _official_alerts():
    """Official warnings: NDMA SACHET public CAP feed for Kerala (carries IMD and Kerala SDMA alerts).
    Returns {district: strongest active alert}. Cached for 10 minutes; keeps the last good result on errors."""
    global _off, _off_success_at
    if time.time() - _off[0] < 600:
        return _off[1]
    out = {}
    try:
        # The site sends this list as RSS or as a web page. The links to the alerts are the same in both.
        page = httpx.get(SACHET_RSS, timeout=5).raise_for_status().text
        links = list(dict.fromkeys(re.findall(r"https://sachet\.ndma\.gov\.in/[^\s\"'<>]*FetchXMLFile\?identifier=\d+", page)))[:40]
        if not links and "CAP" not in page:
            raise ValueError("the alert list was not recognised")
        for old in set(_cap) - set(links):
            del _cap[old]
        with ThreadPoolExecutor(8) as ex:
            files = list(ex.map(_cap_file, links))
        if links and not any(files):
            raise ValueError("no alert could be read")
        for raw in files:
            try:
                cap = ET.fromstring(raw)
            except Exception:
                continue
            ns = {"c": cap.tag.split("}")[0].strip("{")}
            ident, sender = cap.findtext("c:identifier", "", ns), cap.findtext("c:sender", "", ns)
            for info in cap.findall("c:info", ns):
                if not info.findtext("c:language", "en", ns).lower().startswith("en"):
                    continue
                exp = info.findtext("c:expires", "", ns)
                if exp and _t(exp) and _t(exp) < datetime.now(timezone.utc):
                    continue  # already expired
                head, ev = info.findtext("c:headline", "", ns), info.findtext("c:event", "", ns)
                text = f"{head} {ev} {info.findtext('c:description', '', ns)}"
                m = re.search(r"\b(red|orange|yellow|green)\s+(alert|warning)", text, re.I)
                level = m.group(1).capitalize() if m else SEVERITY.get(info.findtext("c:severity", "", ns), "Yellow")
                areas = " ".join(a.findtext("c:areaDesc", "", ns) for a in info.findall("c:area", ns)).lower()
                for d, (_a, _b, towns) in PLACES.items():  # some alerts name only towns, not the district
                    if any(re.search(rf"\b{re.escape(n.lower())}\b", areas) for n in (d, *towns)) and RANK[level] >= RANK[out.get(d, {}).get("level", "Green")]:
                        out[d] = {"level": level, "event": ev, "headline": head, "id": ident, "expires": exp,
                                  "instruction": info.findtext("c:instruction", "", ns),
                                  "source": f"NDMA SACHET ({sender or 'IMD / Kerala SDMA'})"}
        _off_success_at = datetime.now(timezone.utc)
    except Exception as e:
        print("SACHET fetch failed:", e)
        out = _off[1]
    _off = (time.time(), out)
    return out


_wx: dict = {}


_wx_lock = threading.Lock()
_wx_retry_at = 0.0


def _load_forecasts():
    r = httpx.get("https://api.open-meteo.com/v1/forecast", timeout=8, params={
        "latitude": ",".join(str(v[0]) for v in PLACES.values()), "longitude": ",".join(str(v[1]) for v in PLACES.values()),
        "hourly": "precipitation", "forecast_days": 4, "timezone": "Asia/Kolkata"})
    r.raise_for_status()
    hour = datetime.now(IST).hour
    for name, row in zip(PLACES, r.json(), strict=True):
        p = row["hourly"]["precipitation"][hour:hour + 72]
        r24 = round(sum(p[:24]), 1)
        _wx[name] = (time.time(), {"r24": r24, "r72": round(sum(p), 1),
                                   "level": "Red" if r24 > 204 else "Orange" if r24 > 115 else "Yellow" if r24 > 64 else "Green"})


def forecast(d):
    """Rainfall forecast from Open-Meteo (free, no key). Used as a backup when no official warning exists.
    One request brings all districts; pages that ask at the same moment share it."""
    global _wx_retry_at
    with _wx_lock:
        hit = _wx.get(d)
        if hit and time.time() - hit[0] < 1800:
            return hit[1]
        if time.time() >= _wx_retry_at:
            try:
                _load_forecasts()
            except Exception as e:
                print("rain forecast failed:", type(e).__name__)
                _wx_retry_at = time.time() + 60  # do not make every district wait for the same failure
        if d not in _wx or time.time() - _wx[d][0] > 6 * 3600:
            raise RuntimeError("no recent rain forecast")
        return _wx[d][1]  # after a failure: the last good one, which the app marks as stale


_ai: tuple = (0.0, {})  # when to refresh, {district: forecast}
_ai_lock = threading.Lock()


def load_ai():
    """Run the trained model for all districts (weather_ai.py). Every 3 hours, or after 10 minutes if it failed."""
    global _ai
    if not _ai_lock.acquire(blocking=False):
        return  # already running
    try:
        import weather_ai
        _ai = (time.time() + 3 * 3600, weather_ai.predict(PLACES))
    except Exception as e:
        print("AI forecast unavailable:", type(e).__name__, e)
        _ai = (time.time() + 600, {})
    finally:
        _ai_lock.release()


def ai_forecast(d):
    """The AI's chance of heavy rain in the next 3 days. None if it is not ready: nobody waits for it.
    About 7 of 10 of its warnings are false alarms, so it never changes the alert colour the public sees:
    a high risk only warns the admin early and raises the stock reserve."""
    if time.time() > _ai[0]:
        threading.Thread(target=load_ai, daemon=True).start()
    return _ai[1].get(d)


def district_status(d):
    off = official_alerts().get(d)
    ai = ai_forecast(d)
    try:
        fc = forecast(d)
    except Exception:
        fc = None
    level = off["level"] if off else fc["level"] if fc else "Green"
    source = off["source"] if off else "Open-Meteo forecast estimate (no official warning in force)" if fc else "No data"
    updated_at = _off_success_at if off else datetime.fromtimestamp(_wx[d][0], timezone.utc) if fc and d in _wx else None
    freshness_seconds = (datetime.now(timezone.utc) - updated_at).total_seconds() if updated_at else None
    early = level == "Green" and bool(ai) and ai["risk"] == "High"
    return {"district": d, "level": level, "source": source, "official": bool(off), "ai": ai,
            "stock_level": "Yellow" if early else level,  # what to prepare for: can be higher than the public alert
            "source_updated_at": updated_at.isoformat() if updated_at else "",
            "source_stale": freshness_seconds is None or freshness_seconds > (1800 if off else 3600),
            "headline": (off or {}).get("headline", ""), "instruction": (off or {}).get("instruction", ""),
            "expires": (off or {}).get("expires", ""), "alert_id": (off or {}).get("id", ""),
            "rain_24h_mm": fc["r24"] if fc else None, "rain_72h_mm": fc["r72"] if fc else None}


NEED = {"food": lambda p: p / 4, "water": lambda p: p * 3, "medicine": lambda p: p / 20, "clothing": lambda p: p / 5,
        "blankets": lambda p: p / 2, "baby_food": lambda p: p / 40, "sanitary": lambda p: p / 10}
SHARE = {"Green": 0, "Yellow": .15, "Orange": .3, "Red": .5}  # share of one day's need to hold in reserve


def prestock(d, level):
    pop = sum(c.to_dict()["population"] for c in db.collection("camps").where("district", "==", d).stream())
    need = {k: math.ceil(f(pop) * SHARE[level]) for k, f in NEED.items()}
    have = {k: 0 for k in NEED}
    for dp in db.collection("depots").where("district", "==", d).stream():
        for k, v in dp.to_dict()["stock"].items():
            have[k] = have.get(k, 0) + v
    return pop, need, {k: max(0, need[k] - have[k]) for k in need}


@app.get("/districts/{d}/weather")
def weather(d: str, _=Depends(user)):
    if d not in PLACES:
        raise HTTPException(404, "Unknown district")
    st = district_status(d)
    _, need, short = prestock(d, st["stock_level"])
    return {**st, "prestock_needed": need, "prestock_shortfall": short}


@app.get("/alerts")
def all_alerts(_=Depends(user)):
    """One entry per district for the home page."""
    with ThreadPoolExecutor(8) as ex:
        ex.submit(forecast, next(iter(PLACES)))  # load the forecast while the official alerts are being read
        rows = list(ex.map(district_status, PLACES))
    return [{k: r[k] for k in ("district", "level", "source", "official", "headline", "source_updated_at", "source_stale")} for r in rows]
# ---- ALERTS END


class Req(BaseModel):
    client_id: str = Field(min_length=8, max_length=100, pattern=r"^[A-Za-z0-9_-]+$")  # stable across retries
    camp_id: str = Field(min_length=1, max_length=120)
    items: dict[str, int] = Field(min_length=1, max_length=20)


def compare_depots(camp, items):
    """Every depot in the district for this order, best first. A depot that has everything beats one that does not;
    then the quickest road journey wins."""
    def look(x):
        dp = x.to_dict()
        have = dp.get("stock") or {}
        way = trip(camp["road"], (dp["lat"], dp["lon"]), (camp["lat"], camp["lon"]))
        return {"id": x.id, "name": dp["name"], "lat": dp["lat"], "lon": dp["lon"], "km": way["km"], "minutes": way["minutes"],
                "by_road": way["by_road"], "share": sum(min(1, have.get(k, 0) / q) for k, q in items.items()) / len(items),
                "can_send": {k: min(q, have.get(k, 0)) for k, q in items.items()},
                "missing": {k: q - have.get(k, 0) for k, q in items.items() if have.get(k, 0) < q}}
    docs = list(db.collection("depots").where("district", "==", camp["district"]).stream())
    with ThreadPoolExecutor(6) as ex:
        rows = list(ex.map(look, docs))
    rows.sort(key=lambda r: (bool(r["missing"]), -r["share"] if r["missing"] else 0, r["minutes"], r["name"]))
    for r in rows:
        r["percent"] = math.floor(100 * r.pop("share"))
    if rows:
        best = rows[0]
        others = [r for r in rows[1:] if not r["missing"]]
        if best["missing"]:
            why = f"No depot has everything. This one can send the most ({best['percent']}%)" if len(rows) > 1 else f"The only depot in the district. It can send {best['percent']}%"
        elif len(rows) == 1:
            why = "The only depot in the district, and it has everything you need"
        else:
            why = "Has everything you need and is the quickest to reach" if others else "The only depot that has everything you need"
        for r in rows:
            r["recommended"], r["why"] = r is best, why if r is best else ""
    return rows


def _check_items(items):
    if any(k not in SUPPLIES or v < 1 or v > 100000 for k, v in items.items()):
        raise HTTPException(400, "Supply names or quantities are invalid")


class Compare(BaseModel):
    items: dict[str, int] = Field(min_length=1, max_length=20)


@app.post("/camps/{cid}/depots")
def depot_options(cid: str, b: Compare, u=Depends(volunteer)):
    """Compare depots before sending a request. The request then uses the recommended one."""
    _check_items(b.items)
    snap = db.collection("camps").document(cid).get()
    if not snap.exists:
        raise HTTPException(404, "Camp not found")
    require_district(u, snap.to_dict().get("district", ""))
    require_camp(u, cid)
    return compare_depots(snap.to_dict(), b.items)


@app.post("/requests")
def create_request(b: Req, _=Depends(volunteer)):
    ref = db.collection("shipments").document(b.client_id)
    _check_items(b.items)
    request_hash = hashlib.sha256(json.dumps({"camp_id": b.camp_id, "items": b.items}, sort_keys=True).encode()).hexdigest()
    existing_snap = ref.get()
    if existing_snap.exists:
        existing = existing_snap.to_dict()
        if existing.get("request_hash") != request_hash:
            raise HTTPException(409, "This request ID was already used for a different request")
        require_district(_, existing.get("district", ""))
        require_camp(_, existing.get("camp_id", ""))
        return {**existing, "id": ref.id}
    cs = db.collection("camps").document(b.camp_id).get()
    if not cs.exists:
        raise HTTPException(404, "Camp not found")
    camp = cs.to_dict()
    require_district(_, camp.get("district", ""))
    require_camp(_, b.camp_id)
    items = dict(b.items)
    if not items:
        raise HTTPException(400, "Select at least one supply")
    busy = db.collection("shipments").where("camp_id", "==", b.camp_id).where("status", "in", ACTIVE).limit(1).get()
    if busy:
        raise HTTPException(409, "A delivery to this camp is already on its way")
    depots = compare_depots(camp, items)
    if not depots:
        raise HTTPException(409, "No depot is configured for this district")
    best = depots[0]
    doc = {"camp_id": b.camp_id, "camp_name": camp["name"], "district": camp["district"],
           "request_hash": request_hash,
           "depot_id": best["id"], "depot_name": best["name"], "items": {}, "depot_reason": best["why"],
           "priority": urgency(camp)[1], "status": "waiting_driver", "eta_hours": round(best["minutes"] / 60, 1),
           "lat": best["lat"], "lon": best["lon"], "depot_lat": best["lat"], "depot_lon": best["lon"],
           "camp_lat": camp["lat"], "camp_lon": camp["lon"],
           "load_kg": 0,
           "driver_id": "", "driver_name": "", "declined": [], "created": datetime.now(timezone.utc),
           "opened_at": datetime.now(timezone.utc)}
    camp_ref = db.collection("camps").document(b.camp_id)
    depot_ref = db.collection("depots").document(best["id"])
    tx = db.transaction()
    @firestore.transactional
    def _create(transaction):
        existing = ref.get(transaction=transaction)
        if existing.exists:
            prior = existing.to_dict()
            if prior.get("request_hash") != request_hash:
                raise HTTPException(409, "This request ID was already used for a different request")
            return prior, False
        live_camp = camp_ref.get(transaction=transaction).to_dict()
        active_id = live_camp.get("active_request_id")
        if active_id:
            active = db.collection("shipments").document(active_id).get(transaction=transaction)
            if active.exists and active.to_dict().get("status") in ACTIVE:
                raise HTTPException(409, "A delivery to this camp is already on its way")
        depot = depot_ref.get(transaction=transaction).to_dict()
        stock = depot.get("stock", {})
        given = {k: min(q, stock.get(k, 0)) for k, q in items.items() if min(q, stock.get(k, 0)) > 0}
        if not given:
            raise HTTPException(409, "The selected depot has none of these supplies right now")
        delivery = {**doc, "items": given, "load_kg": round(sum(KG[k] * v for k, v in given.items()), 1)}
        transaction.update(depot_ref, {f"stock.{k}": stock.get(k, 0) - v for k, v in given.items()})
        transaction.set(ref, delivery)
        transaction.update(camp_ref, {"active_request_id": b.client_id})
        log_stock(transaction, "dispatched", camp["district"], doc["depot_name"], best["id"], {k: -v for k, v in given.items()},
                  f"Order for {camp['name']}", b.client_id, _.get("uid", "dev"))
        return delivery, True
    created, is_new = _create(tx)
    if is_new:
        notify_drivers(ref.id)
        db.collection("audit_log").add({"kind": "supply_request_created", "shipment_id": ref.id, "camp_id": b.camp_id,
                                        "actor": _.get("uid", "dev"), "created": datetime.now(timezone.utc)})
    return {**ref.get().to_dict(), "id": ref.id}


@app.get("/camps/{cid}/shipments")
def shipments(cid: str, _=Depends(volunteer)):
    camp = db.collection("camps").document(cid).get()
    if not camp.exists:
        raise HTTPException(404, "Camp not found")
    require_district(_, camp.to_dict().get("district", ""))
    require_camp(_, cid)
    docs = db.collection("shipments").where("camp_id", "==", cid).stream()
    return sorted([{**d.to_dict(), "id": d.id} for d in docs], key=lambda s: s["created"], reverse=True)


# ---- Borrowing between camps of one district ----
LEND_KEEP_DAYS = 2  # a camp never lends what its own people need for this many days


def spare_stock(c):
    """What a camp can lend: its counted stock above its own reserve. A Critical camp lends nothing."""
    if urgency(c)[1] == "Critical":
        return {}
    extra = {k: v - math.ceil(NEED[k](c["population"]) * LEND_KEEP_DAYS) for k, v in (c.get("stock") or {}).items() if k in NEED}
    return {k: v for k, v in extra.items() if v > 0}


def _camp_for(cid, u):
    snap = db.collection("camps").document(cid).get()
    if not snap.exists:
        raise HTTPException(404, "Camp not found")
    require_district(u, snap.to_dict().get("district", ""))
    require_camp(u, cid)
    return snap.to_dict()


@app.post("/camps/{cid}/lenders")
def find_lenders(cid: str, b: Compare, u=Depends(volunteer)):
    """Nearby camps that can spare some of these items: the most useful first, then the quickest to reach."""
    _check_items(b.items)
    camp = _camp_for(cid, u)

    def look(x):
        c, spare = x.to_dict(), spare_stock(x.to_dict())
        can = {k: min(q, spare[k]) for k, q in b.items.items() if spare.get(k)}
        if not can:
            return None
        way = trip(min(camp["road"], c["road"]), (c["lat"], c["lon"]), (camp["lat"], camp["lon"]))
        return {"id": x.id, "name": c["name"], "can_lend": can, "km": way["km"], "minutes": way["minutes"], "by_road": way["by_road"],
                "percent": math.floor(100 * sum(can.get(k, 0) / q for k, q in b.items.items()) / len(b.items))}
    others = [x for x in db.collection("camps").where("district", "==", camp["district"]).stream() if x.id != cid]
    with ThreadPoolExecutor(6) as ex:
        rows = [r for r in ex.map(look, others) if r]
    return sorted(rows, key=lambda r: (-r["percent"], r["minutes"]))


class LoanAsk(BaseModel):
    client_id: str = Field(min_length=8, max_length=90, pattern=r"^[A-Za-z0-9_-]+$")
    lender_id: str = Field(min_length=1, max_length=120)
    items: dict[str, int] = Field(min_length=1, max_length=20)


@app.post("/camps/{cid}/borrow", status_code=201)
def ask_loan(cid: str, b: LoanAsk, u=Depends(volunteer)):
    """Ask a nearby camp for supplies. Nothing moves until that camp, or the district admin, approves."""
    _check_items(b.items)
    camp = _camp_for(cid, u)
    lender = db.collection("camps").document(b.lender_id).get()
    if b.lender_id == cid or not lender.exists or lender.to_dict().get("district") != camp["district"]:
        raise HTTPException(400, "Choose another camp in your district")
    spare = spare_stock(lender.to_dict())
    if any(spare.get(k, 0) < v for k, v in b.items.items()):
        raise HTTPException(409, "That camp cannot spare this much")
    ref = db.collection("camp_loans").document(f"{cid}-{b.client_id}")
    if ref.get().exists:
        return {"id": ref.id}  # the same request sent twice
    if any(x.to_dict()["status"] == "asked" for x in db.collection("camp_loans").where("borrower_id", "==", cid).stream()):
        raise HTTPException(409, "You are already waiting for an answer from a camp. Cancel that request first")
    now, name = datetime.now(timezone.utc), lender.to_dict()["name"]
    ref.set({"borrower_id": cid, "borrower": camp["name"], "lender_id": b.lender_id, "lender": name, "district": camp["district"],
             "items": b.items, "status": "asked", "created": now, "asked_by": u.get("uid", "dev")})
    title = f"{camp['name']} asks to borrow supplies"
    body = f"From {name}: " + ", ".join(f"{v} {k}" for k, v in b.items.items()) + ". The camp or you can approve it in the Priority list."
    db.collection("notifications").add({"district": camp["district"], "level": "Yellow", "kind": "camp_loan", "title": title, "body": body,
                                        "source": "Camp request", "created": now, "ack": False})
    try:
        messaging.send(messaging.Message(topic=f"admin-{camp['district']}", data={"district": camp["district"], "kind": "camp_loan"},
                                         notification=messaging.Notification(title=title, body=body)))
    except Exception as e:
        print("push failed:", e)
    return {"id": ref.id}


def _loans(query, cid=None):
    rows = sorted((x.to_dict() | {"id": x.id} for x in query), key=lambda r: r["created"], reverse=True)
    keep = ("id", "borrower", "lender", "items", "status", "created", "shipment_id")
    return [{**{k: r.get(k) for k in keep}, "lending": r["lender_id"] == cid} for r in rows]


@app.get("/camps/{cid}/loans")
def camp_loans(cid: str, u=Depends(volunteer)):
    """Requests this camp made, and requests other camps made to it."""
    _camp_for(cid, u)
    table = db.collection("camp_loans")
    return _loans([*table.where("borrower_id", "==", cid).stream(), *table.where("lender_id", "==", cid).stream()], cid)[:20]


@app.post("/loans/{lid}/{action}")
def answer_loan(lid: str, action: str, u=Depends(volunteer)):
    """approve | decline: the lending camp or the district admin. cancel: the camp that asked."""
    if action not in ("approve", "decline", "cancel"):
        raise HTTPException(404, "Unknown action")
    ref, now = db.collection("camp_loans").document(lid), datetime.now(timezone.utc)
    first = ref.get()
    if not first.exists:
        raise HTTPException(404, "Request not found")
    loan = first.to_dict()
    require_district(u, loan["district"])
    require_camp(u, loan["borrower_id"] if action == "cancel" else loan["lender_id"])
    lender_ref, camp_ref = (db.collection("camps").document(loan[k]) for k in ("lender_id", "borrower_id"))
    ship_ref = db.collection("shipments").document(f"loan-{lid}")
    minutes = None
    if action == "approve":  # the road lookup is slow: do it before the transaction
        a, b = lender_ref.get().to_dict(), camp_ref.get().to_dict()
        if not a or not b:
            raise HTTPException(409, "One of the camps no longer exists")
        minutes = trip(min(a["road"], b["road"]), (a["lat"], a["lon"]), (b["lat"], b["lon"]))["minutes"]

    @firestore.transactional
    def _answer(transaction):
        if ref.get(transaction=transaction).to_dict()["status"] != "asked":
            raise HTTPException(409, "This request was already answered")
        if action != "approve":
            transaction.update(ref, {"status": "declined" if action == "decline" else "cancelled", "answered_at": now, "answered_by": u.get("uid", "dev")})
            return
        lender, camp = lender_ref.get(transaction=transaction).to_dict(), camp_ref.get(transaction=transaction).to_dict()
        if not lender or not camp:
            raise HTTPException(409, "One of the camps no longer exists")
        if camp.get("active_request_id"):
            active = db.collection("shipments").document(camp["active_request_id"]).get(transaction=transaction)
            if active.exists and active.to_dict().get("status") in ACTIVE:
                raise HTTPException(409, "Another delivery to that camp is on its way. Approve this after it arrives")
        items, spare = loan["items"], spare_stock(lender)
        if any(spare.get(k, 0) < v for k, v in items.items()):
            raise HTTPException(409, "The lending camp can no longer spare this much")
        change = {f"stock.{k}": lender["stock"][k] - v for k, v in items.items()}
        change["stock_ts"] = now.timestamp()
        if items.get("food") and lender.get("population", 0) > 0:
            change["days_left"] = max(0, round(lender.get("days_left", 0) - items["food"] * 8 / lender["population"], 1))
        transaction.update(lender_ref, change)
        # From here it is a normal delivery, collected from a camp instead of a depot.
        transaction.set(ship_ref, {
            "kind": "loan", "camp_id": camp_ref.id, "camp_name": camp["name"], "district": loan["district"], "depot_id": lender_ref.id,
            "depot_name": lender["name"], "items": items, "priority": urgency(camp)[1], "status": "waiting_driver",
            "eta_hours": round(minutes / 60, 1), "lat": lender["lat"], "lon": lender["lon"], "depot_lat": lender["lat"], "depot_lon": lender["lon"],
            "camp_lat": camp["lat"], "camp_lon": camp["lon"], "load_kg": round(sum(KG[k] * v for k, v in items.items()), 1),
            "driver_id": "", "driver_name": "", "declined": [], "created": now, "opened_at": now})
        transaction.update(camp_ref, {"active_request_id": ship_ref.id})
        transaction.update(ref, {"status": "approved", "answered_at": now, "answered_by": u.get("uid", "dev"), "shipment_id": ship_ref.id})
        log_stock(transaction, "dispatched", loan["district"], lender["name"], lender_ref.id, {k: -v for k, v in items.items()},
                  f"Lent to {camp['name']}", ship_ref.id, u.get("uid", "dev"))
    _answer(db.transaction())
    if action == "approve":
        notify_drivers(ship_ref.id)
        save_priority(lender_ref.get())
    db.collection("audit_log").add({"kind": f"camp_loan_{action}", "loan_id": lid, "actor": u.get("uid", "dev"), "created": now})
    return {"ok": True}


class Donation(BaseModel):
    client_id: str = Field(min_length=8, max_length=100, pattern=r"^[A-Za-z0-9_-]+$")
    district: str = Field(min_length=1, max_length=80)
    donor: str = Field(min_length=1, max_length=80)
    item: str = Field(min_length=1, max_length=40)
    quantity: int = Field(ge=1, le=100000)
    contact: str = Field(default="", max_length=40)  # phone, shown only to relief volunteers


def match_donation(item, quantity, camps, coming=None):
    """Camps in the district that are short of this item, most urgent first, with how much of the gap the offer covers.
    coming: {camp id: {item: quantity}} already promised to a camp by other donors."""
    out = []
    for c in camps:
        gap = c["short"].get(item, 0) - (coming or {}).get(c["id"], {}).get(item, 0)
        if gap > 0:
            out.append({"camp_id": c["id"], "camp": c["name"], "status": c["status"], "score": c["score"], "short": gap,
                        "covers_percent": min(100, math.floor(100 * quantity / gap))})
    return sorted(out, key=lambda m: (-m["score"], -m["short"]))[:3]


def _district_matches(d):
    """Camps and offers of one district, read once, with what donors have already promised to each camp."""
    camps = [camp_out(x) for x in db.collection("camps").where("district", "==", d).stream()]
    offers = [x.to_dict() | {"id": x.id} for x in db.collection("donations").where("district", "==", d).stream()]
    coming: dict = {}
    for o in offers:
        if o.get("status") == "claimed":
            row = coming.setdefault(o["claimed_by"], {})
            row[o["item"]] = row.get(o["item"], 0) + o["quantity"]
    return camps, offers, coming


@app.get("/districts/{d}/donations")
def donations(d: str, _=Depends(volunteer)):
    if d not in PLACES:
        raise HTTPException(404, "Unknown district")
    require_district(_, d)
    camps, offers, coming = _district_matches(d)
    return [{**{k: v for k, v in o.items() if k != "uid"},
             "matches": match_donation(o["item"], o["quantity"], camps, coming) if o.get("status", "offered") == "offered" else []}
            for o in offers]


@app.get("/districts/{d}/donation-matches")
def donation_matches(d: str, item: str, quantity: int = 1, _=Depends(user)):
    """For donors, before they offer: which camps need this item. Same public information as the Needs page."""
    if d not in PLACES or item not in SUPPLIES or not 1 <= quantity <= 100000:
        raise HTTPException(400, "Choose a valid district, supply and quantity")
    camps, _offers, coming = _district_matches(d)
    return [{k: m[k] for k in ("camp", "status", "short", "covers_percent")} for m in match_donation(item, quantity, camps, coming)]


@app.get("/donations/mine")
def my_offers(u=Depends(user)):
    """A donor's own item offers and what happened to them."""
    rows = [x.to_dict() | {"id": x.id} for x in db.collection("donations").where("uid", "==", u["uid"]).stream()]
    rows = sorted(rows, key=lambda o: o["created"], reverse=True)[:30]
    names = {x.id: (x.to_dict() or {}).get("name", "") for x in
             db.get_all([db.collection("camps").document(i) for i in {o["claimed_by"] for o in rows if o.get("claimed_by")}])}
    return [{"id": o["id"], "district": o["district"], "item": o["item"], "quantity": o["quantity"],
             "status": o.get("status", "offered"), "camp": names.get(o.get("claimed_by"), ""), "created": o["created"]} for o in rows]


@app.post("/donations")
def add_donation(b: Donation, u=Depends(user)):
    if b.district not in PLACES or b.item not in SUPPLIES:
        raise HTTPException(400, "Choose a valid district and supply")
    # Deterministic document key makes queued/offline retries safe.
    ref = db.collection("donations").document(f"public-{b.client_id}")
    record = {**b.model_dump(), "claimed_by": "", "status": "offered", "created": datetime.now(timezone.utc), "uid": u["uid"]}
    try:
        ref.create(record)
    except Exception:
        # A duplicate client ID is the normal offline retry case. Do not replace
        # the original offer or reset its claim state.
        snap = ref.get()
        if not snap.exists:
            raise
        previous = snap.to_dict()
        if previous.get("uid") != u["uid"] or any(previous.get(k) != record[k] for k in b.model_fields):
            raise HTTPException(409, "This offline request ID was already used for a different offer")
    return {"id": ref.id}


@app.post("/donations/{did}/claim")
def claim(did: str, camp_id: str, _=Depends(volunteer)):
    ref = db.collection("donations").document(did)
    camp_ref = db.collection("camps").document(camp_id)
    tx = db.transaction()
    @firestore.transactional
    def _claim(transaction):
        donation, camp = ref.get(transaction=transaction), camp_ref.get(transaction=transaction)
        if not donation.exists or not camp.exists:
            raise HTTPException(404, "Donation or camp not found")
        row, camp_row = donation.to_dict(), camp.to_dict()
        require_district(_, camp_row.get("district", ""))
        require_camp(_, camp_id)
        if row.get("district") != camp_row.get("district"):
            raise HTTPException(400, "The camp must be in the donation's district")
        if row.get("status", "offered") != "offered" or row.get("claimed_by"):
            raise HTTPException(409, "Already claimed")
        transaction.update(ref, {"claimed_by": camp_id, "status": "claimed", "claimed_at": datetime.now(timezone.utc)})
    _claim(tx)
    db.collection("audit_log").add({"kind": "donation_claimed", "donation_id": did, "camp_id": camp_id,
                                    "actor": _.get("uid", "dev"), "created": datetime.now(timezone.utc)})
    return {"ok": True}


@app.post("/donations/{did}/received")
def donation_received(did: str, camp_id: str, u=Depends(volunteer)):
    ref = db.collection("donations").document(did)
    tx = db.transaction()
    @firestore.transactional
    def _receive(transaction):
        snap = ref.get(transaction=transaction)
        if not snap.exists:
            raise HTTPException(404, "Donation not found")
        row = snap.to_dict()
        camp_ref = db.collection("camps").document(camp_id)
        camp = camp_ref.get(transaction=transaction)
        if not camp.exists:
            raise HTTPException(404, "Camp not found")
        require_district(u, camp.to_dict().get("district", ""))
        require_camp(u, camp_id)
        if row.get("claimed_by") != camp_id:
            raise HTTPException(403, "This offer is not claimed by your camp")
        if row.get("status") != "claimed":
            raise HTTPException(409, "This offer is not awaiting pickup")
        transaction.update(ref, {"status": "received", "received_at": datetime.now(timezone.utc)})
        # The donated items are now in the camp's store. A donation is not a resupply, so the resupply time stays.
        camp, item, qty = camp.to_dict(), row["item"], row["quantity"]
        upd = {f"stock.{item}": (camp.get("stock") or {}).get(item, 0) + qty, "stock_ts": time.time()}
        if item == "food" and camp.get("population", 0) > 0:
            upd["days_left"] = round(camp.get("days_left", 0) + qty * 8 / camp["population"], 1)
        transaction.update(camp_ref, upd)
        log_stock(transaction, "donation", camp["district"], camp["name"], camp_id, {item: qty}, f"Donated by {row.get('donor') or 'Anonymous'}",
                  did, u.get("uid", "dev"))
    _receive(tx)
    save_priority(db.collection("camps").document(camp_id).get())
    db.collection("audit_log").add({"kind": "donation_received", "donation_id": did, "camp_id": camp_id,
                                    "actor": u.get("uid", "dev"), "created": datetime.now(timezone.utc)})
    return {"ok": True}


# Town coordinates (approximate) for the three sample camps in each district, in PLACES order.
SAMPLE_CAMPS = {
    "Thiruvananthapuram": [(8.398, 77.085), (8.696, 76.815), (8.738, 76.716)],
    "Kollam": [(9.054, 76.535), (9.001, 76.774), (9.017, 76.926)],
    "Pathanamthitta": [(9.153, 76.731), (9.383, 76.574), (9.385, 76.806)],
    "Alappuzha": [(9.425, 76.464), (9.318, 76.611), (9.684, 76.336)],
    "Kottayam": [(9.442, 76.536), (9.749, 76.396), (9.713, 76.683)],
    "Idukki": [(10.089, 77.060), (9.893, 76.722), (9.757, 77.116)],
    "Ernakulam": [(10.108, 76.351), (9.989, 76.579), (10.141, 76.230)],
    "Thrissur": [(10.311, 76.331), (10.233, 76.195), (10.342, 76.211)],
    "Palakkad": [(10.773, 76.377), (10.699, 76.747), (10.992, 76.464)],
    "Malappuram": [(11.277, 76.226), (10.914, 75.922), (10.976, 76.225)],
    "Kozhikode": [(11.608, 75.592), (11.439, 75.695), (11.417, 75.941)],
    "Wayanad": [(11.609, 76.083), (11.802, 76.004), (11.663, 76.257)],
    "Kannur": [(11.749, 75.489), (11.982, 75.671), (12.105, 75.205)],
    "Kasaragod": [(12.309, 75.090), (12.680, 74.908), (12.257, 75.134)],
}
# One critical, one urgent and one stable camp: (building, population, days of supply left, road, hours since resupply)
SAMPLE_KINDS = [("Govt. HS", 650, .5, 1, 40), ("Community Hall", 400, 3, 1, 24), ("Parish Hall", 180, 6, 2, 6)]
DEPOT_DAYS = 3  # each central depot starts with this many days of supplies for all its camps


def create_samples():
    """Adds 3 sample camps and one central depot to every district that has none yet.
    Districts that already have camps or depots are left alone. Returns how many of each were added."""
    now, added = datetime.now(timezone.utc), {"camps": 0, "depots": 0}
    have = {n: {x.to_dict().get("district") for x in db.collection(n).stream()} for n in added}
    batch = db.batch()

    def add(kind, doc_id, data):
        if data["district"] not in have[kind]:
            batch.create(db.collection(kind).document(doc_id), {**data, "sample": True})
            added[kind] += 1

    for d, (lat, lon, towns) in PLACES.items():
        for i, (building, pop, days, road, hrs) in enumerate(SAMPLE_KINDS):
            clat, clon = SAMPLE_CAMPS[d][i]
            add("camps", f"{d}-{i}".lower(), {
                "district": d, "name": f"{towns[i]} {building}", "population": pop, "days_left": days,
                "road": 0 if towns[i] == "Kuttanad" else road,  # Kuttanad is reached by boat
                "stock": {k: 0 for k in SUPPLIES}, "last_resupply": now - timedelta(hours=hrs),
                "lat": clat, "lon": clon, "updated_ts": 0})
        total = sum(k[1] for k in SAMPLE_KINDS)
        add("depots", f"{d}-0".lower(), {
            "district": d, "name": f"{d} Central Depot", "lat": lat, "lon": lon,
            "stock": {k: math.ceil(NEED[k](total) * DEPOT_DAYS) for k in SUPPLIES}})
    batch.commit()
    return added


@app.post("/admin/seed")
def seed(x_admin_key: str = Header(default="")):
    """Loads sample camps and a central depot for all 14 districts. Replace with real data later."""
    if x_admin_key != os.environ.get("ADMIN_KEY", "-"):
        raise HTTPException(403, "Wrong admin key")
    return {"ok": True, "added": create_samples()}


# ---- Admin messages (district admins) ----
def ai_warning(d, st, ref, known):
    """An early message to the admin when only the AI expects heavy rain. At most one in 3 days."""
    now, ai = datetime.now(timezone.utc), st["ai"]
    if st["stock_level"] == st["level"] or (known.get("ai_sent") and now - known["ai_sent"] < timedelta(days=3)):
        return
    ref.set({"ai_sent": now}, merge=True)
    _, need, short = prestock(d, st["stock_level"])
    gaps = {k: v for k, v in short.items() if v}
    title = f"Early warning for {d}: AI expects heavy rain"
    body = (f"{ai['chance_percent']:g}% chance of {ai['heavy_rain_mm']:g} mm or more in a day within {ai['days_ahead']} days "
            f"(usual for this month: {ai['usual_percent']:g}%). There is no official warning. This is an estimate and can be wrong. "
            + ("To be ready, depots still need: " + ", ".join(f"{v} {k}" for k, v in gaps.items()) + "." if gaps
               else "Depots already hold enough to be ready."))
    db.collection("notifications").add({"district": d, "level": "Yellow", "kind": "ai_early", "title": title, "body": body, "need": need,
                                        "shortfall": short, "source": "AI forecast", "created": now, "ack": False})
    try:
        messaging.send(messaging.Message(topic=f"admin-{d}", data={"district": d, "kind": "ai_early"},
                                         notification=messaging.Notification(title=title, body=body)))
    except Exception as e:
        print("push failed:", e)


def check_alerts():
    """Message each district's admins when a Yellow/Orange/Red alert starts or changes."""
    for d in PLACES:
        st = district_status(d)
        ref = db.collection("alert_state").document(d)
        known = ref.get().to_dict() or {}
        ai_warning(d, st, ref, known)
        key = f"{st['level']}|{st['alert_id']}"
        if key == known.get("key"):
            continue
        ref.set({"key": key, "level": st["level"]}, merge=True)
        if RANK[st["level"]] < 1:
            continue
        pop, need, short = prestock(d, st["level"])
        kind = "alert" if st["official"] else "rainfall forecast"
        title = f"{st['level']} {kind} for {d}: stock emergency materials"
        body = (f"{st['headline'] or 'Heavy rain expected'}. Keep in reserve for {pop} people: "
                f"{need['food']} food kits, {need['water']} L water, {need['medicine']} medicine packs, {need['blankets']} blankets.")
        gaps = {k: v for k, v in short.items() if v}
        if gaps:
            body += " Depots are short of: " + ", ".join(f"{v} {k}" for k, v in gaps.items()) + "."
        if st["instruction"]:
            body += f" Authority advice: {st['instruction'][:200]}"
        db.collection("notifications").add({"district": d, "level": st["level"], "title": title, "body": body,
                                            "need": need, "shortfall": short, "source": st["source"],
                                            "created": datetime.now(timezone.utc), "ack": False})
        try:
            messaging.send(messaging.Message(topic=f"admin-{d}", data={"district": d, "level": st["level"]},
                                             notification=messaging.Notification(title=title, body=body)))
        except Exception as e:
            print("push failed:", e)


def admin(u=Depends(user)):
    if os.getenv("DEV_NO_AUTH") == "1":
        return {"uid": "dev", "district": None}
    if u.get("role") != "admin" or u.get("district") not in PLACES:
        raise HTTPException(403, "District admins only")
    return u


class Device(BaseModel):
    token: str


@app.post("/admin/devices")
def register_device(b: Device, u=Depends(admin)):
    """The admin's phone registers for push messages about its own district."""
    messaging.subscribe_to_topic([b.token], f"admin-{u['district']}")
    return {"ok": True}


@app.get("/admin/notifications")
def inbox(u=Depends(admin)):
    docs = db.collection("notifications").where("district", "==", u["district"]).stream()
    return sorted([{**d.to_dict(), "id": d.id} for d in docs], key=lambda n: n["created"], reverse=True)[:50]


@app.post("/admin/notifications/{nid}/ack")
def ack(nid: str, u=Depends(admin)):
    ref = db.collection("notifications").document(nid)
    if ref.get().to_dict().get("district") != u["district"]:
        raise HTTPException(403, "Not your district")
    ref.update({"ack": True, "ack_by": u["uid"], "ack_at": datetime.now(timezone.utc)})
    db.collection("audit_log").add({"kind": "alert_acknowledged", "notification_id": nid, "district": u["district"],
                                    "actor": u["uid"], "created": datetime.now(timezone.utc)})
    return {"ok": True}


@app.post("/ops/check-alerts")
def run_check(x_admin_key: str = Header(default="")):
    if x_admin_key != os.environ.get("ADMIN_KEY", "-"):
        raise HTTPException(403, "Wrong admin key")
    check_alerts()
    check_stock()
    return {"ok": True}


# ---- Public donations: items and money ----
@app.get("/districts/{d}/needs")
def needs(d: str, _=Depends(user)):
    """For the public: which camps need help. No exact locations or head counts."""
    if d not in PLACES:
        raise HTTPException(404, "Unknown district")
    out = []
    # Read camps directly: camps() is a volunteer-only endpoint and needs a signed-in volunteer.
    rows = [camp_out(x) for x in db.collection("camps").where("district", "==", d).stream()]
    for c in sorted(rows, key=lambda c: -c["score"]):
        out.append({"id": c["id"], "name": c["name"], "status": c["status"], "needs": c["short"]})
    return out


class MoneyOrder(BaseModel):
    district: str = Field(min_length=1, max_length=80)
    camp_id: str = Field(default="", max_length=120)  # empty means the district relief fund
    amount: int = Field(ge=10, le=100000)  # rupees
    donor_name: str = Field(default="", max_length=60)


@app.post("/donations/money/order")
def money_order(b: MoneyOrder, u=Depends(user)):
    if not rzp:
        raise HTTPException(503, "Online payments are not set up yet")
    if b.district not in PLACES or not 10 <= b.amount <= 100000:
        raise HTTPException(400, "Amount must be between 10 and 1,00,000 rupees")
    camp_name = ""
    if b.camp_id:
        camp = db.collection("camps").document(b.camp_id).get()
        if not camp.exists:
            raise HTTPException(404, "Camp not found")
        if camp.to_dict().get("district") != b.district:
            raise HTTPException(400, "The camp must be in the selected district")
        camp_name = camp.to_dict().get("name", "")
    o = rzp.order.create({"amount": b.amount * 100, "currency": "INR"})
    db.collection("money_donations").document(o["id"]).set({
        "district": b.district, "camp_id": b.camp_id, "camp_name": camp_name,
        "amount": b.amount, "donor_name": b.donor_name[:60],
        "status": "created", "created": datetime.now(timezone.utc), "uid": u["uid"]})
    return {"order_id": o["id"], "amount": b.amount * 100, "key_id": os.environ["RAZORPAY_KEY_ID"]}


class Verify(BaseModel):
    razorpay_order_id: str
    razorpay_payment_id: str
    razorpay_signature: str


@app.post("/donations/money/verify")
def money_verify(b: Verify, u=Depends(user)):
    try:
        rzp.utility.verify_payment_signature(b.model_dump())
    except Exception:
        raise HTTPException(400, "Payment could not be verified")
    ref = db.collection("money_donations").document(b.razorpay_order_id)
    snap = ref.get()
    if not snap.exists:
        raise HTTPException(404, "Donation order not found")
    order = snap.to_dict()
    if order.get("uid") != u.get("uid"):
        raise HTTPException(403, "This payment order belongs to another account")
    try:
        payment = rzp.payment.fetch(b.razorpay_payment_id)
    except Exception:
        raise HTTPException(400, "Payment details could not be confirmed")
    if payment.get("order_id") != b.razorpay_order_id or payment.get("amount") != order["amount"] * 100 or payment.get("currency") != "INR" or payment.get("status") != "captured":
        raise HTTPException(400, "Payment does not match this donation order")
    ref.set({"status": "paid", "payment_id": b.razorpay_payment_id, "paid_at": datetime.now(timezone.utc)}, merge=True)
    paid = ref.get().to_dict()
    return {"ok": True, "receipt": money_receipt(b.razorpay_order_id, paid)}


def money_receipt(order_id: str, row: dict):
    paid_at = row.get("paid_at")
    return {
        "receipt_id": f"BF-{order_id}", "order_id": order_id,
        "payment_id": row.get("payment_id", ""), "donor_name": row.get("donor_name", "Anonymous"),
        "amount": row["amount"], "currency": "INR", "district": row["district"],
        "camp_name": row.get("camp_name", ""), "paid_at": paid_at.isoformat() if paid_at else "",
        "status": row.get("status", "created"),
    }


@app.get("/donations/money/receipts")
def money_receipts(u=Depends(user)):
    rows = [x.to_dict() | {"order_id": x.id} for x in db.collection("money_donations").where("uid", "==", u["uid"]).stream()]
    paid = [money_receipt(r["order_id"], r) for r in rows if r.get("status") == "paid"]
    return sorted(paid, key=lambda r: r["paid_at"], reverse=True)


@app.post("/webhooks/razorpay")
async def razorpay_hook(request: Request, x_razorpay_signature: str = Header(default="")):
    """Razorpay calls this when a payment succeeds, even if the donor closed the app."""
    body = (await request.body()).decode()
    try:
        rzp.utility.verify_webhook_signature(body, x_razorpay_signature, os.environ["RAZORPAY_WEBHOOK_SECRET"])
    except Exception:
        raise HTTPException(400, "Bad signature")
    ev = json.loads(body)
    if ev.get("event") == "payment.captured":
        pay = ev.get("payload", {}).get("payment", {}).get("entity", {})
        if not pay.get("order_id"):
            return {"ok": True}
        ref = db.collection("money_donations").document(pay["order_id"])
        snap = ref.get()
        if snap.exists:
            order = snap.to_dict()
            if pay.get("amount") == order["amount"] * 100 and pay.get("currency") == "INR":
                ref.set({"status": "paid", "payment_id": pay["id"], "paid_at": datetime.now(timezone.utc)}, merge=True)
    return {"ok": True}


@app.get("/districts/{d}/funds")
def funds(d: str, _=Depends(user)):
    if d not in PLACES:
        raise HTTPException(404, "Unknown district")
    rows = [x.to_dict() for x in db.collection("money_donations").where("district", "==", d).where("status", "==", "paid").stream()]
    by_camp: dict = {}
    for r in rows:
        by_camp[r["camp_id"]] = by_camp.get(r["camp_id"], 0) + r["amount"]
    return {"total": sum(r["amount"] for r in rows), "count": len(rows), "district_fund": by_camp.get("", 0),
            "by_camp": {k: v for k, v in by_camp.items() if k}}


# ---- Delivery staff: choosing a driver, notifying, tracking ----
# DRIVER START
PICK_MINUTES = 5  # drivers choose orders themselves for this long; then the best driver is offered it
ACTIVE = ["waiting_driver", "assigned", "accepted", "in_transit"]
KG = {"food": 5, "water": 1, "medicine": .5, "clothing": 1, "blankets": 1.5, "baby_food": .5, "sanitary": .4}  # kg per unit
VEHICLE = {"bike": 20, "auto": 150, "van": 800, "truck": 3000, "boat": 400}  # load capacity in kg
# how suitable each vehicle is for the camp's road: 0 blocked, 1 difficult, 2 open
FIT = {0: {"boat": 1}, 1: {"van": 1, "auto": .7, "truck": .6, "bike": .5, "boat": .1},
       2: {"van": 1, "truck": .9, "auto": .9, "bike": .8, "boat": .1}}


def driver_score(dist, vehicle, load, road, idle_h, active, critical):
    """Weighted score from 0 to 1. Higher is better. Critical camps care mostly about speed (distance)."""
    prox = 1 / (1 + dist / 10)                                  # close to the depot
    fit = min(1, VEHICLE.get(vehicle, 100) / load) if load else 1  # can carry the whole load
    suit = FIT[road].get(vehicle, .2)                           # right vehicle for the road
    idle = min(1, idle_h / 6)                                   # fairness: who has waited longest
    free = 1 / (1 + active)                                     # fewer deliveries in hand
    w = (.5, .25, .15, 0, .1) if critical else (.35, .25, .15, .1, .15)
    parts = (prox, fit, suit, idle, free)
    return round(sum(a * b for a, b in zip(w, parts)), 3), parts
# DRIVER END


def pick_driver(s, exclude):
    road = db.collection("camps").document(s["camp_id"]).get().to_dict()["road"]
    drivers = [d for d in db.collection("drivers").where("district", "==", s["district"]).stream()
               if d.to_dict().get("status") == "available" and driver_approval(d.to_dict()) == "approved" and d.id not in exclude]
    if not drivers:
        return None
    busy: dict = {}
    for x in db.collection("shipments").where("status", "in", ACTIVE).stream():
        x = x.to_dict()
        if x.get("driver_id"):
            busy[x["driver_id"]] = busy.get(x["driver_id"], 0) + 1
    now, ranked = datetime.now(timezone.utc), []
    for d in drivers:
        v = d.to_dict()
        location_time = v.get("location_updated")
        location_fresh = location_time and (now - location_time).total_seconds() <= 600
        dist = km(v["lat"], v["lon"], s["depot_lat"], s["depot_lon"]) if location_fresh and "lat" in v and "lon" in v else 25
        idle = (now - v["last_assigned"]).total_seconds() / 3600 if v.get("last_assigned") else 6
        sc, _ = driver_score(dist, v["vehicle"], s["load_kg"], road, idle, busy.get(d.id, 0), s["priority"] == "Critical")
        ranked.append((sc, d, v, dist))
    sc, d, v, dist = max(ranked, key=lambda r: r[0])
    return d, v, f"{v['vehicle']}, {dist:.1f} km from the depot, score {sc}"


def _push_driver(token, sid, title, body):
    if not token:
        return
    try:
        messaging.send(messaging.Message(token=token, data={"shipment_id": sid},
                                         notification=messaging.Notification(title=title, body=body)))
    except Exception as e:
        print("driver push failed:", e)


def _what(s):
    return ", ".join(f"{q} {k}" for k, q in s["items"].items()) + f" ({s['load_kg']} kg) for {s['camp_name']}"


def notify_drivers(sid):
    """Tell every on-duty driver in the district that a new order is open. The first to choose it gets it."""
    s = db.collection("shipments").document(sid).get().to_dict()
    for d in db.collection("drivers").where("district", "==", s["district"]).stream():
        v = d.to_dict()
        if v.get("status") == "available" and driver_approval(v) == "approved":
            _push_driver(v.get("token"), sid, f"New order in {s['district']}",
                         f"{_what(s)}. Priority: {s['priority']}. Open the app to choose it.")


def assign_driver(sid):
    """Backup when nobody chooses an order in time: offer it to the best on-duty driver."""
    ref = db.collection("shipments").document(sid)
    s = ref.get().to_dict()
    best = pick_driver(s, s.get("declined", []))
    now = datetime.now(timezone.utc)
    if best:
        d, v, why = best
        upd = {"status": "assigned", "driver_id": d.id, "driver_name": v["name"], "assigned_at": now, "assign_reason": why}
    else:  # nobody free: open it to everyone again (drivers who declined may be offered again)
        upd = {"status": "waiting_driver", "driver_id": "", "driver_name": "", "declined": [], "opened_at": now}

    @firestore.transactional
    def _offer(transaction):
        cur = ref.get(transaction=transaction).to_dict()
        # A driver may have chosen or accepted the order in the meantime: never take it away from them.
        if cur["status"] not in ("waiting_driver", "assigned") or cur.get("driver_id") != s.get("driver_id"):
            return False
        transaction.update(ref, upd)
        return True
    if _offer(db.transaction()) and best:
        d.reference.update({"last_assigned": now})
        _push_driver(v.get("token"), sid, f"New delivery: collect from {s['depot_name']}",
                     f"{_what(s)}. Priority: {s['priority']}. Please accept within {PICK_MINUTES} minutes.")


def retry_assignments():
    """Every minute: offer orders nobody chose in time, and hand on offers nobody accepted in time."""
    cutoff = datetime.now(timezone.utc) - timedelta(minutes=PICK_MINUTES)
    for x in db.collection("shipments").where("status", "in", ["waiting_driver", "assigned"]).stream():
        s = x.to_dict()
        if (s["assigned_at"] if s["status"] == "assigned" else s.get("opened_at", s["created"])) > cutoff:
            continue
        if s["status"] == "assigned":
            x.reference.update({"declined": firestore.ArrayUnion([s["driver_id"]])})
        assign_driver(x.id)


def driver(u=Depends(user)):
    if os.getenv("DEV_NO_AUTH") == "1" or u.get("role") == "driver":
        return u
    raise HTTPException(403, "Delivery staff only")


def _require_approved(me: dict):
    if driver_approval(me) != "approved":
        raise HTTPException(403, "Your district admin has to approve your account first" if driver_approval(me) == "pending"
                            else "Your account has been blocked by the district admin")


class DriverMe(BaseModel):
    status: str | None = None  # available | offline
    lat: float | None = Field(default=None, ge=-90, le=90)
    lon: float | None = Field(default=None, ge=-180, le=180)
    token: str | None = Field(default=None, max_length=4096)  # push token of the driver's phone


@app.patch("/driver/me")
def driver_me(b: DriverMe, u=Depends(driver)):
    upd = {k: v for k, v in b.model_dump().items() if v is not None}
    if upd.get("status") not in (None, "available", "offline"):
        raise HTTPException(400, "Status must be available or offline")
    if upd.get("status") == "available":
        _require_approved(db.collection("drivers").document(u["uid"]).get().to_dict() or {})
    if "lat" in upd and "lon" in upd:
        upd["location_updated"] = datetime.now(timezone.utc)
    db.collection("drivers").document(u["uid"]).set(upd, merge=True)
    return {"ok": True}


@app.get("/driver/me")
def driver_get(u=Depends(driver)):
    return db.collection("drivers").document(u["uid"]).get().to_dict() or {}


@app.get("/driver/tasks")
def driver_tasks(u=Depends(driver)):
    rows = [{**x.to_dict(), "id": x.id} for x in db.collection("shipments").where("driver_id", "==", u["uid"]).stream()]
    return sorted([r for r in rows if r["status"] in ACTIVE], key=lambda r: r["created"])


def _driver_load(uid):
    """Kilograms this driver has already agreed to carry."""
    return sum(x.to_dict().get("load_kg", 0) for x in db.collection("shipments").where("driver_id", "==", uid).stream()
               if x.to_dict().get("status") in ("accepted", "in_transit"))


@app.get("/driver/orders")
def driver_orders(u=Depends(driver)):
    """Open orders in the driver's own district, most urgent first."""
    me = db.collection("drivers").document(u["uid"]).get().to_dict() or {}
    district = u.get("district") or me.get("district")
    capacity = VEHICLE.get(me.get("vehicle"), 100)
    free = max(0, capacity - _driver_load(u["uid"]))
    if driver_approval(me) != "approved":
        return {"district": district, "approval": driver_approval(me), "capacity_kg": capacity, "free_kg": round(free, 1), "orders": []}
    out = []
    for x in db.collection("shipments").where("district", "==", district).where("status", "==", "waiting_driver").stream():
        s = x.to_dict()
        road = (db.collection("camps").document(s["camp_id"]).get().to_dict() or {}).get("road", 1)
        way = trip(road, (s["depot_lat"], s["depot_lon"]), (s["camp_lat"], s["camp_lon"]))
        out.append({"id": x.id, **{k: s[k] for k in ("camp_name", "depot_name", "items", "load_kg", "priority", "created")},
                    "distance_km": way["km"], "minutes": way["minutes"], "by_road": way["by_road"],
                    "fits": s["load_kg"] <= free})
    rank = {"Critical": 0, "Urgent": 1}
    return {"district": district, "approval": "approved", "capacity_kg": capacity, "free_kg": round(free, 1),
            "orders": sorted(out, key=lambda o: (rank.get(o["priority"], 2), o["created"]))}


@app.get("/driver/history")
def driver_history(u=Depends(driver)):
    """Deliveries this driver has completed, newest first."""
    rows = []
    for x in db.collection("shipments").where("driver_id", "==", u["uid"]).where("status", "==", "delivered").stream():
        s = x.to_dict()
        took = (s["delivered_at"] - s["collected_at"]).total_seconds() / 60 if s.get("collected_at") and s.get("delivered_at") else None
        rows.append({"id": x.id, **{k: s.get(k) for k in ("camp_name", "depot_name", "items", "load_kg", "priority", "delivered_at")},
                     "minutes": round(took) if took is not None else None})
    rows.sort(key=lambda r: r["delivered_at"] or datetime.min.replace(tzinfo=timezone.utc), reverse=True)
    return {"total": len(rows), "total_kg": round(sum(r["load_kg"] or 0 for r in rows), 1), "deliveries": rows[:100]}


@app.post("/driver/orders/{sid}/claim")
def claim_order(sid: str, u=Depends(driver)):
    """The driver chooses an open order. The transaction makes sure only one driver can get it."""
    ref, me_ref = db.collection("shipments").document(sid), db.collection("drivers").document(u["uid"])
    now = datetime.now(timezone.utc)

    @firestore.transactional
    def _claim(transaction):
        snap, me = ref.get(transaction=transaction), me_ref.get(transaction=transaction).to_dict() or {}
        if not snap.exists or snap.to_dict().get("district") != (u.get("district") or me.get("district")):
            raise HTTPException(404, "Order not found in your district")
        _require_approved(me)
        if me.get("status") != "available":
            raise HTTPException(409, "Turn on On duty before choosing an order")
        if snap.to_dict().get("status") != "waiting_driver":
            raise HTTPException(409, "Another driver already has this order")
        transaction.update(ref, {"status": "accepted", "driver_id": u["uid"], "driver_name": me.get("name", ""),
                                 "assigned_at": now, "accepted_at": now, "assign_reason": "chosen by the driver"})
        transaction.update(me_ref, {"last_assigned": now})
    _claim(db.transaction())
    db.collection("audit_log").add({"kind": "delivery_claimed", "shipment_id": sid, "actor": u["uid"], "created": now})
    return {"ok": True}


class Loc(BaseModel):
    lat: float = Field(ge=-90, le=90)
    lon: float = Field(ge=-180, le=180)


@app.post("/driver/tasks/{sid}/location")
def driver_location(sid: str, b: Loc, u=Depends(driver)):
    ref = db.collection("shipments").document(sid)
    snap = ref.get()
    if not snap.exists or snap.to_dict().get("driver_id") != u["uid"]:
        raise HTTPException(403, "Not your delivery")
    if snap.to_dict().get("status") != "in_transit":
        raise HTTPException(409, "Location updates are available while in transit")
    ref.update({"lat": b.lat, "lon": b.lon})
    return {"ok": True}


class DeliveryProof(BaseModel):
    receiver_name: str | None = Field(default=None, max_length=100)
    photo_base64: str | None = Field(default=None, max_length=700000)
    signature: str | None = Field(default=None, max_length=12000)


@app.post("/driver/tasks/{sid}/{action}")
def driver_action(sid: str, action: str, proof: DeliveryProof | None = None, u=Depends(driver)):
    """action: accept | decline | collected | delivered"""
    ref = db.collection("shipments").document(sid)
    now = datetime.now(timezone.utc)
    tx = db.transaction()
    @firestore.transactional
    def _transition(transaction):
        snap = ref.get(transaction=transaction)
        if not snap.exists or snap.to_dict().get("driver_id") != u["uid"]:
            raise HTTPException(403, "Not your delivery")
        current = snap.to_dict()
        transitions = {
            "accept": ("assigned", "accepted"),
            "collected": ("accepted", "in_transit"),
            "delivered": ("in_transit", "delivered"),
        }
        if action == "decline" and current.get("status") in ("assigned", "accepted"):
            transaction.update(ref, {"declined": firestore.ArrayUnion([u["uid"]]), "status": "waiting_driver",
                                     "driver_id": "", "driver_name": "", "opened_at": now})
            return current.get("status"), True
        if action not in transitions or current.get("status") != transitions[action][0]:
            raise HTTPException(409, "That step is not available right now")
        next_status = transitions[action][1]
        upd = {"status": next_status}
        if action == "accept": upd["accepted_at"] = now
        if action == "collected": upd["collected_at"] = now
        if action == "delivered":
            if proof is None:
                raise HTTPException(400, "Delivery proof is required")
            receiver = (proof.receiver_name or "").strip()
            photo = proof.photo_base64
            signature = proof.signature
            if not receiver or len(receiver) > 100 or not (photo or signature):
                raise HTTPException(400, "Add the receiver's name and a photo or signature")
            proof_record = {"shipment_id": sid, "receiver_name": receiver, "created": now}
            if photo:
                try:
                    raw = base64.b64decode(photo, validate=True)
                except Exception:
                    raise HTTPException(400, "Delivery photo is invalid")
                if len(raw) > 500_000:
                    raise HTTPException(413, "Delivery photo must be smaller than 500 KB")
                if not raw.startswith(b"\xff\xd8"):
                    raise HTTPException(400, "Delivery photo must be a JPEG image")
                proof_record["photo_base64"] = photo
            if signature:
                try:
                    strokes = json.loads(signature)
                    if not isinstance(strokes, list) or len(strokes) > 1024 or not any(point is not None for point in strokes):
                        raise ValueError()
                    for point in strokes:
                        if point is None:
                            continue
                        if (not isinstance(point, list) or len(point) != 2 or
                                any(not isinstance(v, (int, float)) or not 0 <= v <= 1 for v in point)):
                            raise ValueError()
                except Exception:
                    raise HTTPException(400, "Signature data is invalid")
                proof_record["signature"] = signature
            camp_ref = db.collection("camps").document(current["camp_id"])
            camp_snap = camp_ref.get(transaction=transaction)
            if not camp_snap.exists:
                raise HTTPException(409, "Camp record is missing")
            camp = camp_snap.to_dict()
            stock = camp.get("stock", {})
            camp_update = {f"stock.{k}": stock.get(k, 0) + q for k, q in current.get("items", {}).items()}
            if camp.get("population", 0) > 0:
                camp_update["days_left"] = round(camp.get("days_left", 0) + current.get("items", {}).get("food", 0) * 8 / camp["population"], 1)
            if camp.get("active_request_id") == sid:
                camp_update["active_request_id"] = firestore.DELETE_FIELD
            camp_update["last_resupply"], camp_update["stock_ts"] = now, now.timestamp()
            transaction.update(camp_ref, camp_update)
            transaction.set(db.collection("delivery_proofs").document(sid), proof_record)
            log_stock(transaction, "delivered", current["district"], current["camp_name"], current["camp_id"], current.get("items", {}),
                      f"From {current.get('depot_name', 'the depot')}", sid, u["uid"])
            upd.update({"delivered_at": now, "inventory_applied": True, "has_delivery_proof": True})
        transaction.update(ref, upd)
        return next_status, False
    _, declined = _transition(tx)
    if declined:
        notify_drivers(sid)
    if action == "delivered":
        save_priority(db.collection("camps").document(ref.get().to_dict()["camp_id"]).get())
    db.collection("audit_log").add({"kind": f"delivery_{action}", "shipment_id": sid, "actor": u["uid"], "created": now})
    return {"ok": True}


@app.get("/shipments/{sid}/track")
def track(sid: str, u=Depends(volunteer)):
    """Live tracking for the camp: where the driver is, the steps so far and a rough arrival time."""
    snap = db.collection("shipments").document(sid).get()
    if not snap.exists:
        raise HTTPException(404, "Delivery not found")
    s = snap.to_dict()
    require_district(u, s.get("district", ""))
    require_camp(u, s.get("camp_id", ""))
    out = {k: s.get(k) for k in ("status", "items", "load_kg", "priority", "depot_name", "camp_name", "depot_lat", "depot_lon",
                                 "camp_lat", "camp_lon", "created", "accepted_at", "collected_at", "delivered_at")}
    camp, depot = (s["camp_lat"], s["camp_lon"]), (s["depot_lat"], s["depot_lon"])
    road = (db.collection("camps").document(s["camp_id"]).get().to_dict() or {}).get("road", 1)
    out.update({"id": sid, "driver": None, "position": None, "eta_minutes": None})
    # The driver's details and position are only shared while this delivery is in their hands.
    if s["status"] in ("accepted", "in_transit"):
        d = db.collection("drivers").document(s["driver_id"]).get().to_dict() or {}
        out["driver"] = {"name": s.get("driver_name", ""), "phone": d.get("phone", ""), "vehicle": d.get("vehicle", "")}
        seen = d.get("location_updated")
        since = s.get("collected_at") or s.get("accepted_at")
        age = (datetime.now(timezone.utc) - seen).total_seconds() if seen else None
        if seen and "lat" in d and "lon" in d and (age <= 600 or (since and seen >= since)):
            here = (d["lat"], d["lon"])
            out["position"] = {"lat": d["lat"], "lon": d["lon"], "age_seconds": max(0, round(age))}
            way = trip(road, here, camp) if s["status"] == "in_transit" else trip(road, here, depot, camp)
            return {**out, "eta_minutes": way["minutes"], "distance_km": way["km"], "route": way["line"], "by_road": way["by_road"]}
    way = trip(road, depot, camp)
    return {**out, "distance_km": way["km"], "route": way["line"], "by_road": way["by_road"]}


@app.get("/shipments/{sid}/proof")
def delivery_proof(sid: str, _=Depends(volunteer)):
    shipment = db.collection("shipments").document(sid).get()
    if not shipment.exists or shipment.to_dict().get("status") != "delivered":
        raise HTTPException(404, "Delivery proof not found")
    require_district(_, shipment.to_dict().get("district", ""))
    require_camp(_, shipment.to_dict().get("camp_id", ""))
    proof = db.collection("delivery_proofs").document(sid).get()
    if not proof.exists:
        raise HTTPException(404, "Delivery proof not found")
    return proof.to_dict()


# ---- District admin dashboard: pre-stock, camp details, donations ----
# DASHBOARD START
MIN_RESERVE = 0.10  # always keep at least 10% of one day's need in the depots, even with no weather alert


def reserve_share(level):
    return max(SHARE[level], MIN_RESERVE)


def district_scope(district: str | None = None, u=Depends(user)):
    """District admins see their own district. The central super-admin can open any of the 14 with ?district=Name."""
    if u.get("role") == "admin" and u.get("district") in PLACES:
        return u["district"]
    if u.get("role") == "super_admin" and district in PLACES:
        return district
    raise HTTPException(403, "District admin access required")


def _paid(d):
    return [x.to_dict() | {"id": x.id} for x in db.collection("money_donations")
            .where("district", "==", d).where("status", "==", "paid").stream()]


def _reserve(d, level):
    """Population, depots, stock held, reserve needed and the gap, for one district."""
    pop = sum(c.to_dict()["population"] for c in db.collection("camps").where("district", "==", d).stream())
    depots = [{"id": x.id, "name": x.to_dict()["name"], "stock": x.to_dict()["stock"]}
              for x in db.collection("depots").where("district", "==", d).stream()]
    have = {k: sum(dp["stock"].get(k, 0) for dp in depots) for k in NEED}
    needed = {k: math.ceil(f(pop) * reserve_share(level)) for k, f in NEED.items()}
    return pop, depots, have, needed, {k: max(0, needed[k] - have[k]) for k in NEED}


@app.get("/admin/prestock")
def admin_prestock(d: str = Depends(district_scope)):
    """Emergency reserve to hold for the district, what the depots hold now, and the gap."""
    st = district_status(d)
    pop, depots, have, needed, short = _reserve(d, st["stock_level"])
    plan = lambda share: {k: math.ceil(f(pop) * share) for k, f in NEED.items()}
    return {"district": d, "population": pop, "level": st["level"], "headline": st["headline"], "source": st["source"],
            "ai": st["ai"], "ai_raised": st["stock_level"] != st["level"],
            "reserve_percent": round(reserve_share(st["stock_level"]) * 100), "min_reserve_percent": round(MIN_RESERVE * 100),
            "needed": needed, "have": have, "shortfall": short, "depots": depots,
            "if_alert": {lvl: plan(sh) for lvl, sh in SHARE.items() if sh}}


def check_stock():
    """Message district admins when depot stock is below the reserve, also when there is no weather alert."""
    for d in PLACES:
        st = district_status(d)
        pop, _, _, needed, short = _reserve(d, st["stock_level"])
        gaps = {k: v for k, v in short.items() if v}
        ref = db.collection("stock_state").document(d)
        key = ",".join(sorted(gaps))  # the same items still short: do not repeat the message
        if key == (ref.get().to_dict() or {}).get("key", ""):
            continue
        ref.set({"key": key})
        if not gaps:
            continue
        title = f"Insufficient stock in {d}"
        body = (f"Depots hold less than the emergency reserve for {pop:,} people. Short of: "
                + ", ".join(f"{v} {k}" for k, v in gaps.items()) + ". Please arrange more supplies.")
        db.collection("notifications").add({"district": d, "level": st["level"], "kind": "low_stock", "title": title,
                                            "body": body, "need": needed, "shortfall": short, "source": "Depot stock check",
                                            "created": datetime.now(timezone.utc), "ack": False})
        try:
            messaging.send(messaging.Message(topic=f"admin-{d}", data={"district": d, "kind": "low_stock"},
                                             notification=messaging.Notification(title=title, body=body)))
        except Exception as e:
            print("push failed:", e)


@app.get("/admin/camp-details")
def admin_camp_details(d: str = Depends(district_scope)):
    money: dict = {}
    for r in _paid(d):
        if r["camp_id"]:
            money[r["camp_id"]] = money.get(r["camp_id"], 0) + r["amount"]
    live = {}
    for x in db.collection("shipments").where("status", "in", ACTIVE).stream():
        s = x.to_dict()
        if s["district"] == d:
            live[s["camp_id"]] = {"id": x.id, "status": s["status"], "driver": s.get("driver_name", ""), "items": s["items"]}
    vols: dict = {}
    for x in db.collection("account_profiles").where("district", "==", d).where("role", "==", "volunteer").stream():
        p = x.to_dict()
        if p.get("active", True) and p.get("camp_id"):
            vols.setdefault(p["camp_id"], []).append(p["username"])
    rows = [{**camp_out(doc), "money_received": money.get(doc.id, 0), "active_delivery": live.get(doc.id),
             "volunteers": vols.get(doc.id, [])} for doc in db.collection("camps").where("district", "==", d).stream()]
    return sorted(rows, key=lambda c: -c["score"])


@app.get("/admin/loans")
def admin_loans(d: str = Depends(district_scope)):
    return [r for r in _loans(db.collection("camp_loans").where("district", "==", d).stream()) if r["status"] == "asked"]


@app.get("/admin/inventory")
def admin_inventory(d: str = Depends(district_scope)):
    """One view of all relief stock in the district: incoming, available and distributed."""
    _, depots, have, needed, short = _reserve(d, district_status(d)["stock_level"])
    camps = [(x.id, x.to_dict()) for x in db.collection("camps").where("district", "==", d).stream()]
    moves = [x.to_dict() for x in db.collection("inventory_log").where("district", "==", d).stream()]
    ships = [x.to_dict() for x in db.collection("shipments").where("district", "==", d).stream()]
    gifts = [x.to_dict() for x in db.collection("donations").where("district", "==", d).stream()]

    def total(rows):
        out = {k: 0 for k in SUPPLIES}
        for items in rows:
            for k, v in (items or {}).items():
                out[k] = out.get(k, 0) + v
        return out
    incoming = total(m["items"] for m in moves if m["kind"] == "incoming")
    moving = total(s["items"] for s in ships if s["status"] in ACTIVE)
    # Supplies lent by one camp to another were already distributed once: do not count them again.
    sent = total(s["items"] for s in ships if s["status"] == "delivered" and s.get("kind") != "loan")
    in_camps = total(c.get("stock") for _, c in camps)
    given = total({g["item"]: g["quantity"]} for g in gifts if g.get("status") == "received")
    promised = total({g["item"]: g["quantity"]} for g in gifts if g.get("status") == "claimed")
    recent = sorted(moves, key=lambda m: m["created"], reverse=True)[:40]
    return {"district": d, "depots": depots,
            "camps": [{"id": i, "name": c["name"], "stock": c.get("stock") or {}, "short": shortages(c)} for i, c in camps],
            "items": [{"item": k, "incoming": incoming[k], "available": have[k], "on_the_way": moving[k], "distributed": sent[k],
                       "in_camps": in_camps[k], "donated": given[k], "donations_coming": promised[k], "reserve": needed[k], "short_by": short[k]}
                      for k in SUPPLIES],
            "moves": [{k: m.get(k) for k in ("kind", "place", "items", "source", "created")} for m in recent]}


@app.get("/admin/donations")
def admin_donations(d: str = Depends(district_scope)):
    paid = _paid(d)
    names = {x.id: x.to_dict().get("name", x.id) for x in db.collection("camps").where("district", "==", d).stream()}
    by_camp: dict = {}
    for r in paid:
        by_camp[r["camp_id"]] = by_camp.get(r["camp_id"], 0) + r["amount"]
    recent = sorted(paid, key=lambda r: r["paid_at"], reverse=True)[:30]
    oldest = datetime.min.replace(tzinfo=timezone.utc)
    offers = sorted((x.to_dict() | {"id": x.id} for x in db.collection("donations").where("district", "==", d).stream()),
                    key=lambda o: o.get("created") or oldest, reverse=True)
    by_item: dict = {}
    for o in offers:
        row = by_item.setdefault(o["item"], {"offered": 0, "claimed": 0, "received": 0})
        st = o.get("status", "offered")
        row[st] = row.get(st, 0) + o["quantity"]
    return {"district": d,
            "money": {"total": sum(r["amount"] for r in paid), "count": len(paid), "district_fund": by_camp.get("", 0),
                      "by_camp": [{"camp_id": k, "camp_name": names.get(k, k), "amount": v} for k, v in by_camp.items() if k],
                      "recent": [{"receipt_id": f"BF-{r['id']}", "amount": r["amount"],
                                  "to": r.get("camp_name") or "District relief fund", "donor": r.get("donor_name") or "Anonymous",
                                  "paid_at": r["paid_at"].astimezone(IST).strftime("%d %b %Y, %I:%M %p")} for r in recent]},
            "items": {"by_item": by_item,
                      "offers": [{"id": o["id"], "item": o["item"], "quantity": o["quantity"], "donor": o["donor"],
                                  "status": o.get("status", "offered"), "camp": names.get(o.get("claimed_by", ""), "")}
                                 for o in offers[:50]]}}


@app.get("/super-admin/overview")
def super_overview(_=Depends(super_admin)):
    """One line per district for the central administrator."""
    def one(d):
        st = district_status(d)
        cs = [camp_out(x) for x in db.collection("camps").where("district", "==", d).stream()]
        _, _, _, _, short = _reserve(d, st["stock_level"])
        offers = db.collection("donations").where("district", "==", d).stream()
        return {"district": d, "level": st["level"], "camps": len(cs), "population": sum(c["population"] for c in cs),
                "critical": sum(c["status"] == "Critical" for c in cs), "urgent": sum(c["status"] == "Urgent" for c in cs),
                "money_total": sum(r["amount"] for r in _paid(d)), "items_short": sum(1 for v in short.values() if v),
                "open_offers": sum(1 for x in offers if x.to_dict().get("status", "offered") == "offered")}
    with ThreadPoolExecutor(8) as ex:
        return list(ex.map(one, PLACES))
# DASHBOARD END

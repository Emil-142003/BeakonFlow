# BeaconFlow: Flutter + FastAPI + Firebase

Flutter app (volunteers) -> FastAPI (Python) -> Firebase (Auth + Firestore). Official alerts come from the NDMA SACHET feed (IMD and Kerala SDMA); Open-Meteo rainfall forecast is the backup (free, no key).

## 1. Firebase
1. Create a Firebase project. Enable **Authentication > Email/Password** (for existing driver accounts) and **Firestore**.
2. Authentication > Sign-in method: also enable **Anonymous** (lets the public donate without an account). Volunteers and admins use username/password through the backend custom-token exchange.
3. Publish the included `firestore.rules` file, which denies direct client database access. The backend service account accesses Firestore with Admin privileges.
   From the project root, run `firebase deploy --only firestore:rules --project YOUR_FIREBASE_PROJECT_ID` after installing/logging into Firebase CLI.
4. Project settings > Service accounts > generate a key, save as `backend/serviceAccountKey.json`.
5. The first central administrator is created once by the backend bootstrap command below. Do not create volunteer/admin users in Firebase Authentication manually.

## 2. Backend
```
cd backend
pip install -r requirements.txt
export FIREBASE_KEY_PATH=serviceAccountKey.json ADMIN_KEY=change-me
uvicorn main:app --reload --host 0.0.0.0
curl -X POST localhost:8000/admin/seed -H "x-admin-key: change-me"   # 3 sample camps + 1 central depot per district
```
Docs at http://localhost:8000/docs. Use DEV_NO_AUTH=1 only for local testing.

### Username accounts and district admins
- From `backend/`, run `FIREBASE_KEY_PATH=serviceAccountKey.json python bootstrap_superadmin.py` once. It prompts for a username and a strong password without echoing the password. This creates the central super-admin; it cannot be created through the public API.
- The super-admin signs in with that username in the app and creates district admins. Each district admin signs in with the username/password provided by the super-admin and can create, list, and disable volunteer accounts only for their own district. Each volunteer account is assigned to one camp, and its API access is restricted to that camp. Volunteers sign in with the credentials their district admin provides; no volunteer email address is needed.
- Account passwords are salted PBKDF2 hashes stored in the backend-only `account_credentials` collection. Keep `serviceAccountKey.json` private, use HTTPS when hosted, and do not use the sample `ADMIN_KEY` value in production.
- Existing driver accounts continue to use Firebase email/password. Donors can continue anonymously.
- Volunteers order supplies, update camp data and track deliveries. Admins get the alert inbox and push messages. Everyone else (including anonymous donors) only sees alerts, needs and can donate items or money.
- Every 15 minutes the backend reads the official alert feed (NDMA SACHET, Kerala) and, when a district goes Yellow, Orange or Red (or the alert changes), it saves a message and sends a push to that district's admins. Test it now: `curl -X POST localhost:8000/ops/check-alerts -H "x-admin-key: change-me"`.
- Push needs Firebase Cloud Messaging: `flutterfire configure` sets it up. On iOS, upload an APNs key in Firebase.
- Official alerts are matched to districts by district name in the alert's area text. Check the live feed once to confirm the wording (e.g. `https://sachet.ndma.gov.in/cap_public_website/rss/rss_kerala.xml`).

### Delivery staff and driver choice
- Drivers register in the app: **Driver? Sign in with email** > **New driver? Create an account**, with name, phone, email, password, district and vehicle. After that they sign in with email and password, and the dashboard shows their own district. The district admin must approve each new driver (**Manage > Drivers**) before they can go on duty or take orders, and can block a driver later. You can still add a driver by hand: `python make_user.py ravi@example.com driver Idukki van "Ravi K" 98xxxxxx21` (vehicle: bike, auto, van, truck or boat).
- When a volunteer sends a request, the backend picks the depot and the order appears to every driver in that district, most urgent first. On-duty drivers also get a push notification and can choose the order; the first one gets it. If nobody chooses it within 5 minutes, the backend scores the on-duty drivers and offers it to the best one. Score (0 to 1) = distance from the driver to the depot, whether the vehicle can carry the load, whether the vehicle suits the camp's road (a boat for blocked roads), how long the driver has been waiting for work, and how many deliveries they already hold. For Critical camps distance counts most and fairness is ignored.
- The offered driver has 5 minutes to accept. If they don't answer, the next best driver gets it. If they decline, or give back an order they chose, it opens to everyone in the district again.
- Flow: waiting for a driver, accepted (chosen by a driver, or offered and accepted), collected (in transit), delivered. To complete a delivery, the driver records the receiver's name and captures a photo or signature. Volunteers can view this proof on the shipment. Delivered items update camp stock. Location is sent every 30 seconds while on duty, so volunteers see live positions.
- Live tracking: volunteers tap a delivery to see the driver on a map, the arrival estimate, the steps so far and a call button. It refreshes every 10 seconds; drivers send their position about every 30 seconds. Map tiles come from OpenStreetMap's public server, which is meant for light use: switch `lib/tracking.dart` to a tile provider before a large rollout. Routes, distances and arrival times follow the roads using an OSRM routing server; the backend sends it only coordinates. The public OSRM server is also for light use: set `ROUTER_URL` to your own for a large rollout. If it cannot be reached, or the road is blocked, straight-line estimates are shown as a dashed line.
- District admins add, edit and remove camps (up to 3 per district) and depots under **Manage > Camps and depots**. Drivers see their completed deliveries with the history button.
- Phone setup: the Android manifest already includes the location permissions. Drivers must allow location to go on duty, and a notification shows while their location is shared, also when another app is open. iOS needs location usage text plus `NSCameraUsageDescription` in `Info.plist` for delivery photos.
- UPI app handoff: enable UPI Intent for the Razorpay account if it is not already active. In generated `ios/Runner/Info.plist`, add these schemes inside the root `<dict>` so Checkout can detect installed UPI apps. Merge with any existing `LSApplicationQueriesSchemes` key instead of adding a duplicate.
```xml
<key>LSApplicationQueriesSchemes</key>
<array>
    <string>tez</string>
    <string>phonepe</string>
    <string>paytmmp</string>
    <string>credpay</string>
    <string>mobikwik</string>
    <string>in.fampay.app</string>
    <string>bhim</string>
    <string>amazonpay</string>
    <string>navi</string>
    <string>kiwi</string>
    <string>payzapp</string>
    <string>jupiter</string>
    <string>omnicard</string>
    <string>icici</string>
    <string>popclubapp</string>
    <string>sbiyono</string>
    <string>myjio</string>
    <string>slice-upi</string>
    <string>bobupi</string>
    <string>shriramone</string>
    <string>indusmobile</string>
    <string>whatsapp</string>
    <string>kotakbank</string>
</array>
```

### Money donations (Razorpay)
- Create a Razorpay account (test mode first), put the keys in the environment (see `.env.example`), and add a webhook to `https://YOUR-SERVER/webhooks/razorpay` for the `payment.captured` event.
- Flow: the app asks the backend for an order and opens Razorpay Standard Checkout. On mobile, donors can choose UPI and then an available app such as Google Pay, PhonePe or Paytm; the app opens with payment details filled in and returns the donor to BeaconFlow after approval. Cards and net banking remain available. The backend verifies the signature and confirms the captured payment, owner, order, amount and currency before recording it. The `payment.captured` webhook also records it if the donor closes the app.
- After payment verification, the donor sees an in-app receipt with a receipt ID, payment ID, amount, destination and timestamp. Receipts remain available under **My receipts** for that signed-in Firebase account and can be copied as text. These are payment receipts, not tax certificates. No receipt email is sent because this project has no email delivery service configured.
- Money donations need an internet connection and run on Android and iOS (not web). Before going live, the account holder must be a registered organisation allowed to collect donations; check this with your college or the organisation you work with.

## 3. Project modules
1. **Weather forecasting and alerts**: official NDMA SACHET warnings, the Open-Meteo rain forecast, and a trained AI model (`backend/weather_ai.py`) for the chance of 64.5 mm or more in a day within 3 days. A high AI risk warns the district admin early and raises the depot reserve to 15%. It never changes the public alert colour.
2. **Data acquisition**: volunteers record people, days of supplies, road, last resupply and the counted stock of their camp.
3. **Urgency and priority list**: a weighted score (rules, not a trained model): supplies left 40, people 20, road 20, time since resupply 20. Critical from 60, Urgent from 40. The admin's **Priority list** shows the points behind each score; the latest scores are stored in `priority_scores`.
4. **Inventory**: the admin's **Inventory** tab shows supplies arrived, in depots, on the way and distributed, low stock, and a record of every movement (`inventory_log`).
5. **Depot and route**: before a request is sent, the depots are compared by stock and road travel time, and the best one is recommended.
6. **GPS tracking**: volunteers and admins follow a delivery on the map.
7. **Donation exchange**: offers are matched to camps short of that item, most urgent first. Received items are added to the camp's stock, and donors see the status of their offers.

**Borrowing between camps**: when a camp runs short, its volunteer can ask another camp in the same district (**Request supplies > Borrow from a nearby camp**). Only counted stock above the lending camp's own 2-day reserve can be lent, and a Critical camp lends nothing. The lending camp's volunteer or the district admin approves, and it becomes a normal delivery with a driver and tracking.

### AI weather model
- Data: ECMWF IFS daily weather from Open-Meteo, 14 districts, 2017 to 2026. Learns from 2017-2022, chosen on 2023, tested on 2024-2026.
- Test result (random forest): finds 59% of heavy rain cases, and 31% of its warnings are right. The ordinary rain forecast at the 64.5 mm mark finds 21%, with 55% of its warnings right. All figures are in `backend/ai_data/weather_report.json`.
- Train again from `backend/`: `python weather_ai.py download`, then `python weather_ai.py train`. Needed if scikit-learn is updated.

## 4. Flutter app
```
cd app
flutter create .            # adds android/ios folders (keeps lib/ and pubspec.yaml)
dart pub global activate flutterfire_cli && flutterfire configure   # makes lib/firebase_options.dart
flutter pub get
flutter run --dart-define=API=http://10.0.2.2:8000     # Android emulator; use your server URL on a phone
```
Android needs `<uses-permission android:name="android.permission.INTERNET"/>` (flutter create adds it for debug only; add it to the main manifest for release) and `android:usesCleartextTraffic="true"` if you test over plain http.

## Notes
- Offline: network-failed writes are queued on the phone and replayed when the network returns. Supply requests and public item offers use stable client IDs for idempotent replay. Server-rejected queue entries remain visible in the app and can be retried after the cause is resolved. Camp edits use last-write-wins by timestamp.
- District alert views include the last successful source check time and mark data stale after its freshness window.
- Supply dispatch and depot stock reservation happen in a Firestore transaction. A camp can have one active request at a time. When a driver marks a delivery complete, all delivered items are added to camp stock once; food also updates the estimated days of supply.
- Driver GPS and delivery actions use `/driver/tasks/{id}/location` and `/driver/tasks/{id}/{action}`. Only the assigned driver can update a delivery, and location updates are accepted while it is in transit.
- Camp changes, donation claims, alert acknowledgements and delivery milestones are recorded in the backend-only `audit_log` collection.
- Public item offers validate district, item and quantity. Volunteers can claim an offer only for a camp in the same district and mark it received after pickup; the donor's contact is only returned to authenticated volunteers.

## 5. Version 1.2 changes
- Payment verification now checks order ownership and confirms the captured Razorpay payment amount, currency and order. Camp donation targets must belong to the selected district.
- Supply requests now reserve depot inventory atomically and prevent concurrent active requests for the same camp. Delivery inventory is credited once per completed shipment.
- Offline item offers have stable client IDs, so replay does not duplicate or reset a claimed offer. Rejected offline writes remain visible with a retry action.
- Item donation offers now track offered, claimed and received states for pickup coordination.
- Donation offers, camp updates, request quantities, GPS coordinates and district endpoints have server-side validation.
- Driver selection ignores GPS coordinates older than ten minutes; the app shows when alert or forecast data is stale.
- Drivers must add a receiver name and photo or signature to mark delivery complete; proof is stored in the backend-only `delivery_proofs` collection and can be opened by volunteers.
- The app has an English/Malayalam language toggle, with Malayalam UI strings for key volunteer, donor, admin and driver workflows plus Flutter's Malayalam Material labels.
- Razorpay Flutter Checkout is pinned to a release with UPI Intent support. The donor flow explains the app switch; iOS app-detection schemes are documented above.
- Captured money donations return a receipt in the app and are retrievable later from the signed-in donor's **My receipts** list. Receipt text can be copied; email delivery is not configured.
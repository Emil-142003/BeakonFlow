"""Creates district admin accounts from a CSV file that you fill in.

    cd backend
    python create_district_admins.py district_admins.csv --check     # only checks the file, touches nothing
    FIREBASE_KEY_PATH=serviceAccountKey.json python create_district_admins.py district_admins.csv

The CSV has three columns: district,username,password  (a district can have more than one row).
Usernames: 3 to 30 characters, letters, numbers, dot, underscore or hyphen (saved in lowercase).
Passwords: 8 to 128 characters. Rows that are already created are skipped, so you can run it again.
The file holds passwords in plain text: keep it out of git and chat, and delete it when you are done."""
import csv, os, re, sys

DISTRICTS = ["Thiruvananthapuram", "Kollam", "Pathanamthitta", "Alappuzha", "Kottayam", "Idukki", "Ernakulam",
             "Thrissur", "Palakkad", "Malappuram", "Kozhikode", "Wayanad", "Kannur", "Kasaragod"]
BY_LOWER = {d.lower(): d for d in DISTRICTS}


def read_rows(path):
    """Returns (rows, problems). Problems never include passwords."""
    rows, problems, seen, blank = [], [], set(), []
    with open(path, newline="", encoding="utf-8-sig") as f:
        reader = csv.DictReader(f)
        if [h.strip().lower() for h in (reader.fieldnames or [])][:3] != ["district", "username", "password"]:
            return [], ["The first line must be: district,username,password"]
        for n, r in enumerate(reader, start=2):
            district_raw, user, pw = (r.get("district") or "").strip(), (r.get("username") or "").strip().lower(), r.get("password") or ""
            if not user and not pw:
                blank.append(district_raw)
                continue
            district = BY_LOWER.get(district_raw.lower())
            if not district:
                problems.append(f"line {n}: '{district_raw}' is not one of the 14 districts")
            if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{2,29}", user):
                problems.append(f"line {n}: username '{user}' must be 3-30 characters (letters, numbers, . _ -)")
            if not 8 <= len(pw) <= 128:
                problems.append(f"line {n}: the password for '{user}' must be 8 to 128 characters")
            if user in seen:
                problems.append(f"line {n}: username '{user}' appears twice")
            seen.add(user)
            rows.append((district, user, pw))
    covered = {r[0] for r in rows}
    missing = [d for d in DISTRICTS if d not in covered]
    if missing:
        problems.append("no username yet for: " + ", ".join(missing) + " (they will be skipped)")
    return rows, problems


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        sys.exit(__doc__)
    rows, problems = read_rows(args[0])
    hard = [p for p in problems if not p.startswith("no username yet")]
    for p in problems:
        print("-", p)
    if hard:
        sys.exit("\nFix the lines above and run again. Nothing was created.")
    print(f"\nThe file looks good: {len(rows)} account(s) for {len({r[0] for r in rows})} district(s).")
    if "--check" in sys.argv:
        return
    os.environ.setdefault("FIREBASE_KEY_PATH", "serviceAccountKey.json")
    from fastapi import HTTPException
    from main import _create_managed_account
    made = skipped = 0
    for district, user, pw in rows:
        try:
            _create_managed_account(user, pw, "admin", district)
            made += 1
            print(f"created {user} ({district})")
        except HTTPException as e:
            skipped += 1
            print(f"skipped {user} ({district}): {e.detail}")
    print(f"\nDone: {made} created, {skipped} skipped. Delete {args[0]} now that the accounts exist.")


if __name__ == "__main__":
    main()
    
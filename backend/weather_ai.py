"""AI weather forecast: the chance of heavy rain in each Kerala district over the next 3 days.

The model learns from past daily weather (ECMWF IFS analysis, from Open-Meteo, no key) and is used on the last
45 days from the same source. Run these once, from the backend folder:

    python weather_ai.py download    # about 10 minutes, saves ai_data/weather_daily.csv and past_rain_forecasts.csv
    python weather_ai.py train       # saves ai_data/weather_model.joblib and ai_data/weather_report.json

"Heavy rain" is the India Meteorological Department definition: 64.5 mm or more in one day.
Years are kept apart: the model learns from 2017-2022, is chosen on 2023, and is scored once on 2024-2026.
"""
import csv, json, math, sys, time
from datetime import date, timedelta
from pathlib import Path

import httpx
import numpy as np

DATA = Path(__file__).parent / "ai_data"
FORECASTS = DATA / "past_rain_forecasts.csv"
CSV, MODEL, REPORT = DATA / "weather_daily.csv", DATA / "weather_model.joblib", DATA / "weather_report.json"
HEAVY_MM, DAYS_AHEAD, HISTORY = 64.5, 3, 30
VARS = ["precipitation_sum", "temperature_2m_mean", "dew_point_2m_mean", "relative_humidity_2m_mean",
        "surface_pressure_mean", "wind_speed_10m_max", "wind_direction_10m_dominant", "cloud_cover_mean"]
FIRST, LAST = "2017-01-02", "2026-12-12"


def _fetch(url, places, **params):
    """{district: (dates, array of days x VARS)}"""
    names = list(places)
    r = httpx.get(url, timeout=90, params={
        "latitude": ",".join(str(places[n][0]) for n in names), "longitude": ",".join(str(places[n][1]) for n in names),
        "daily": ",".join(VARS), "timezone": "Asia/Kolkata", "models": "ecmwf_ifs", **params})
    r.raise_for_status()
    rows = r.json()
    rows = rows if isinstance(rows, list) else [rows]
    return {n: (x["daily"]["time"], np.array([x["daily"][v] for v in VARS], dtype=float).T) for n, x in zip(names, rows)}


def download(places):
    DATA.mkdir(exist_ok=True)
    out = []
    for i, n in enumerate(places):
        if i:
            time.sleep(40)  # stay inside the free hourly limit
        dates, a = _fetch("https://archive-api.open-meteo.com/v1/archive", {n: places[n]}, start_date=FIRST, end_date=LAST)[n]
        out += [[n, d, *row] for d, row in zip(dates, a.tolist())]
        print(n, len(dates), "days", flush=True)
    with open(CSV, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["district", "date", *VARS])
        w.writerows(out)


def download_forecasts(places):
    """What the ordinary rain forecast said at the time (kept since 2024), to compare the AI with it."""
    out = []
    for i, n in enumerate(places):
        if i:
            time.sleep(15)
        r = httpx.get("https://previous-runs-api.open-meteo.com/v1/forecast", timeout=120, params={
            "latitude": places[n][0], "longitude": places[n][1], "timezone": "Asia/Kolkata", "start_date": "2024-01-01", "end_date": LAST,
            "hourly": ",".join(f"precipitation_previous_day{k}" for k in (1, 2, 3))})
        r.raise_for_status()
        h = r.json()["hourly"]
        a = np.array([h[f"precipitation_previous_day{k}"] for k in (1, 2, 3)], dtype=float).reshape(3, -1, 24).sum(2)
        out += [[n, d, *np.round(a[:, j], 1)] for j, d in enumerate(t[:10] for t in h["time"][::24])]
        print(n, flush=True)
    with open(FORECASTS, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["district", "date", "made_1_day_before", "made_2_days_before", "made_3_days_before"])
        w.writerows(out)


def features(dates, cube):
    """cube: districts x days x VARS. One row per district and day, using only that day and earlier days."""
    n_d, n_t, _ = cube.shape
    rain, wind, ang = cube[:, :, 0], cube[:, :, 5], np.radians(cube[:, :, 6])
    base = {v: cube[:, :, i] for i, v in enumerate(VARS) if v != "wind_direction_10m_dominant"}
    base["wind_from_west"], base["wind_from_south"] = -wind * np.sin(ang), -wind * np.cos(ang)
    past = lambda a, k: np.stack([np.roll(a, s, axis=1) for s in range(k)])
    f = dict(base)
    for k in (3, 7, 14, HISTORY):
        f[f"rain_sum_{k}d"] = past(rain, k).sum(0)
    f["rain_max_7d"] = past(rain, 7).max(0)
    for v in ("surface_pressure_mean", "dew_point_2m_mean", "cloud_cover_mean", "wind_from_west"):
        f[f"{v}_change_1d"] = base[v] - np.roll(base[v], 1, axis=1)
        f[f"{v}_change_3d"] = base[v] - np.roll(base[v], 3, axis=1)
    f["pressure_vs_30d"] = base["surface_pressure_mean"] - past(base["surface_pressure_mean"], HISTORY).mean(0)
    for name, a in (("rain", rain), ("rain_max_7d", f["rain_max_7d"]), ("west_wind", base["wind_from_west"])):
        f[f"kerala_mean_{name}"] = np.broadcast_to(a.mean(0), rain.shape)
    f["kerala_max_rain"] = np.broadcast_to(rain.max(0), rain.shape)
    day = np.array([date.fromisoformat(d).timetuple().tm_yday for d in dates]) / 365.25 * 2 * math.pi
    f["season_sin"], f["season_cos"] = np.broadcast_to(np.sin(day), rain.shape), np.broadcast_to(np.cos(day), rain.shape)
    f["district_no"] = np.broadcast_to(np.arange(n_d)[:, None], rain.shape)
    return list(f), np.stack(list(f.values()), axis=2)


def _load(names):
    rows: dict = {}
    with open(CSV) as f:
        for r in csv.DictReader(f):
            rows.setdefault(r["district"], []).append((r["date"], [float(r[v]) if r[v] not in ("", "nan") else np.nan for v in VARS]))
    dates = [d for d, _ in rows[names[0]]]
    assert all([d for d, _ in rows[n]] == dates for n in names), "the districts have different days"
    return dates, np.array([[v for _, v in rows[n]] for n in names])


def _scores(y, p, limit):
    """Plain measures for a rare event. p: predicted chance (or any score), limit: warn at or above this."""
    from sklearn.metrics import average_precision_score, roc_auc_score
    warn = p >= limit
    hit, false, miss = int((warn & y).sum()), int((warn & ~y).sum()), int((~warn & y).sum())
    return {"average_precision": round(float(average_precision_score(y, p)), 3), "roc_auc": round(float(roc_auc_score(y, p)), 3),
            "precision": round(hit / max(1, hit + false), 3), "recall": round(hit / max(1, hit + miss), 3),
            "f1": round(2 * hit / max(1, 2 * hit + false + miss), 3), "hits": hit, "false_alarms": false, "misses": miss,
            "correct_quiet_days": int((~warn & ~y).sum())}


def _best_limit(y, p):
    from sklearn.metrics import precision_recall_curve
    pr, rc, th = precision_recall_curve(y, p)
    return float(th[np.argmax(2 * pr[:-1] * rc[:-1] / np.maximum(pr[:-1] + rc[:-1], 1e-9))])


def _compare_with_forecast(names, dates, days, test, y, models):
    """On the days where the ordinary forecast of that time is known: is the AI better, worse, or useful next to it?"""
    if not FORECASTS.exists():
        return None
    told = {(r["district"], r["date"]): [float(r[f"made_{k}_before"]) for k in ("1_day", "2_days", "3_days")] for r in csv.DictReader(open(FORECASTS))}
    when = [d for d, t in zip(days, test) if t]
    nxt = {d: dates[i + 1: i + 4] for i, d in enumerate(dates)}
    miss = [np.nan] * 3
    fc = np.array([[max(told.get((n, nxt[d][k]), miss)[k] for k in range(3)) for d in when] for n in names]).reshape(-1)
    ok, yt = ~np.isnan(fc), y[:, test].reshape(-1)
    out = {"cases": int(ok.sum()), "heavy": int(yt[ok].sum()), "from": when[0], "to": when[-1],
           f"Ordinary forecast says {HEAVY_MM} mm or more": _scores(yt[ok], fc[ok], HEAVY_MM)}
    for n, (p, limit) in models.items():
        out[n] = _scores(yt[ok], p[ok], limit)
        out["Either of the two warns"] = _scores(yt[ok], ((p[ok] >= limit) | (fc[ok] >= HEAVY_MM)).astype(float), .5)
    for k, v in out.items():
        print(k, v)
    return out


def train(names):
    import joblib, sklearn
    from sklearn.ensemble import HistGradientBoostingClassifier, RandomForestClassifier
    from sklearn.linear_model import LogisticRegression
    from sklearn.metrics import brier_score_loss
    from sklearn.pipeline import make_pipeline
    from sklearn.preprocessing import StandardScaler
    dates, cube = _load(names)
    cols, X = features(dates, cube)
    rain, T = cube[:, :, 0], len(dates)
    # Label: does any of the next 3 days reach the heavy rain mark?
    ahead = np.stack([rain[:, HISTORY + 1 + s: T - DAYS_AHEAD + 1 + s] for s in range(DAYS_AHEAD)]).max(0)
    keep = slice(HISTORY, T - DAYS_AHEAD)
    X, days = X[:, keep], dates[keep]
    y = ahead >= HEAVY_MM
    years = np.array([int(d[:4]) for d in days])
    # The last days of each part look into the next part: leave them out.
    edge = np.array([d[5:] >= "12-29" for d in days])
    part = {"train": (years <= 2022) & ~edge, "validation": (years == 2023) & ~edge, "test": years >= 2024}
    pick = lambda k: (X[:, part[k]].reshape(-1, len(cols)), y[:, part[k]].reshape(-1))
    (Xa, ya), (Xv, yv), (Xt, yt) = (pick(k) for k in part)
    assert not np.isnan(Xa).any() and not np.isnan(Xt).any(), "some weather values are missing"
    print({k: (len(pick(k)[1]), int(pick(k)[1].sum())) for k in part}, len(cols), "inputs")
    models = {"Logistic regression": make_pipeline(StandardScaler(), LogisticRegression(alpha=20, max_iter=3000)),
              "Random forest": RandomForestClassifier(400, min_samples_leaf=15, max_features=.3, n_jobs=-1, random_state=1),
              "Gradient boosting": HistGradientBoostingClassifier(learning_rate=.04, max_iter=200, max_leaf_nodes=12,
                                                                  min_samples_leaf=60, l2_regularization=5, random_state=1)}
    # Simple forecasts the AI has to beat.
    month = np.array([int(d[5:7]) - 1 for d in days])
    usual = np.array([[(y[i, part["train"] & (np.minimum(abs(month - m), 12 - abs(month - m)) <= 0)].sum() + y[:, part["train"] & (month == m)].mean() * 60)
                       / ((part["train"] & (month == m)).sum() + 60) for m in range(12)] for i in range(len(names))])
    base = {"Usual for the district and month": usual[:, month], "Rain in the last 3 days": X[:, :, cols.index("rain_sum_3d")]}
    table, fitted = {}, {}
    for n, m in models.items():
        m.fit(Xa, ya)
        fitted[n] = (m, m.predict_proba(Xv)[:, 1], m.predict_proba(Xt)[:, 1])
    for n, p in base.items():
        fitted[n] = (None, p[:, part["validation"]].reshape(-1), p[:, part["test"]].reshape(-1))
    for n, (_, pv, pt) in fitted.items():
        limit = _best_limit(yv, pv)
        table[n] = {"limit": round(limit, 4), "validation": _scores(yv, pv, limit), "test": _scores(yt, pt, limit)}
        print(f"{n:34} val AP {table[n]['validation']['average_precision']}  test", table[n]["test"])
    best = max(models, key=lambda n: table[n]["validation"]["average_precision"])
    model, _, pt = fitted[best]
    against = _compare_with_forecast(names, dates, days, part["test"], y, {best: (pt, table[best]["limit"])})
    bins = [(0, .02), (.02, .05), (.05, .1), (.1, .2), (.2, .4), (.4, 1.01)]
    reliability = [{"predicted": f"{round(a * 100)}-{min(100, round(b * 100))}%", "cases": int(k.sum()), "average_predicted": round(float(pt[k].mean()) * 100, 1),
                    "actually_happened": round(float(yt[k].mean()) * 100, 1)} for a, b in bins if (k := (pt >= a) & (pt < b)).any()]
    report = {"task": f"Chance of {HEAVY_MM} mm or more in one day, within the next {DAYS_AHEAD} days", "chosen_model": best,
              "data": {"source": "ECMWF IFS daily weather from Open-Meteo", "from": dates[0], "to": dates[-1], "districts": len(names),
                       "district_days": int(y.size), "heavy_rain_cases": int(y.sum()),
                       "parts": {k: {"years": {"train": "2017-2022", "validation": "2023", "test": "2024-2026"}[k], "cases": int(len(pick(k)[1])),
                                     "heavy": int(pick(k)[1].sum())} for k in part}},
              "results": table, "brier": {"model": round(float(brier_score_loss(yt, pt)), 4),
                                          "usual": round(float(brier_score_loss(yt, fitted["Usual for the district and month"][2])), 4)},
              "reliability": reliability, "against_the_ordinary_forecast": against, "inputs": cols, "scikit_learn": sklearn.__version__}
    joblib.dump({"model": model, "cols": cols, "names": names, "limit": table[best]["limit"], "usual": usual, "version": sklearn.__version__}, MODEL)
    REPORT.write_text(json.dumps(report, indent=1))
    print("chosen:", best, report["brier"])
    for r in reliability:
        print(r)


_model = None


def predict(places):
    """{district: chance of heavy rain in the next 3 days}, from the last complete days. One web request for all districts."""
    global _model
    if _model is None:
        import joblib, sklearn
        m = joblib.load(MODEL)
        if m["version"] != sklearn.__version__:
            raise RuntimeError(f"the weather model was made with scikit-learn {m['version']}: run python weather_ai.py train again")
        _model = m
    names = _model["names"]
    got = _fetch("https://api.open-meteo.com/v1/forecast", {n: places[n] for n in names}, past_days=HISTORY + 5, forecast_days=1)
    dates = got[names[0]][0][:-1]  # today is not over yet
    cols, X = features(dates, np.array([got[n][1][:-1] for n in names]))
    last = X[:, -1]
    if cols != _model["cols"] or np.isnan(last).any():
        raise ValueError("recent weather is incomplete")
    chance, limit = _model["model"].predict_proba(last)[:, 1], _model["limit"]
    month = int(dates[-1][5:7]) - 1
    return {n: {"chance_percent": round(float(p) * 100, 1), "usual_percent": round(float(_model["usual"][i, month]) * 100, 1),
                "risk": "High" if p >= limit else "Moderate" if p >= limit / 2 else "Low",
                "rain_last_7_days_mm": round(float(last[i, cols.index("rain_sum_7d")]), 1), "based_on_weather_until": dates[-1],
                "days_ahead": DAYS_AHEAD, "heavy_rain_mm": HEAVY_MM} for i, (n, p) in enumerate(zip(names, chance))}


if __name__ == "__main__":
    import ast
    # Read PLACES from main.py without starting the API.
    tree = ast.parse((Path(__file__).parent / "main.py").read_text())
    PLACES = next(ast.literal_eval(n.value) for n in tree.body if isinstance(n, ast.Assign) and getattr(n.targets[0], "id", "") == "PLACES")
    {"download": lambda: (download(PLACES), download_forecasts(PLACES)), "forecasts": lambda: download_forecasts(PLACES), "train": lambda: train(list(PLACES))}[sys.argv[1]]()

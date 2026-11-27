"""
Synthetic data generator for the ride-hailing OLTP database (Telangana + Andhra Pradesh).

Produces:
  sql/02_oltp_seed_data.sql   -> INSERT statements (no LOAD DATA / local_infile needed)
  data/*.csv                  -> the same data as CSV, for reference / Excel

Deterministic: fixed random seed, so every run gives identical data.
Realistic patterns baked in:
  * morning (8-10) and evening (18-21) peaks, late-night weekend demand
  * surge pricing in peaks, higher in busy zones
  * cancellations higher in evening peak and long waits
  * payment mix skewed to UPI
  * ~40 deliberately dirty trips to exercise the ETL data-quality rules
"""
import csv, os, random
from datetime import datetime, timedelta, date

random.seed(31370)
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SQL_OUT = os.path.join(ROOT, "sql", "02_oltp_seed_data.sql")
CSV_DIR = os.path.join(ROOT, "data")

START = datetime(2026, 7, 1)
END = datetime(2026, 10, 31, 23, 59)

# ---------------------------------------------------------------- zones
# Five cities across Telangana and Andhra Pradesh. Hierarchy: zone -> city -> state.
ZONES = [  # name, area_type, city, state, popularity weight
    ("HITEC City", "IT Hub", "Hyderabad", "Telangana", 15),
    ("Gachibowli", "IT Hub", "Hyderabad", "Telangana", 13),
    ("Banjara Hills", "Commercial", "Hyderabad", "Telangana", 11),
    ("Kukatpally", "Residential", "Hyderabad", "Telangana", 10),
    ("Secunderabad", "Transit", "Hyderabad", "Telangana", 10),
    ("RGI Airport", "Transit", "Hyderabad", "Telangana", 7),
    ("Hanamkonda", "Residential", "Warangal", "Telangana", 4),
    ("Kazipet", "Transit", "Warangal", "Telangana", 3),
    ("RK Beach", "Commercial", "Visakhapatnam", "Andhra Pradesh", 7),
    ("Madhurawada", "IT Hub", "Visakhapatnam", "Andhra Pradesh", 6),
    ("Gajuwaka", "Residential", "Visakhapatnam", "Andhra Pradesh", 5),
    ("Vizag Airport", "Transit", "Visakhapatnam", "Andhra Pradesh", 3),
    ("Benz Circle", "Commercial", "Vijayawada", "Andhra Pradesh", 6),
    ("Vijayawada Junction", "Transit", "Vijayawada", "Andhra Pradesh", 5),
    ("Gollapudi", "Residential", "Vijayawada", "Andhra Pradesh", 3),
    ("Alipiri", "Transit", "Tirupati", "Andhra Pradesh", 5),
    ("Tiruchanoor", "Residential", "Tirupati", "Andhra Pradesh", 3),
]
NZ = len(ZONES)
ZONE_W = [z[4] for z in ZONES]
CITY_ZONES = {}
for _i, _z in enumerate(ZONES, start=1):
    CITY_ZONES.setdefault(_z[2], []).append(_i)
AIRPORTS = {6, 12}
IT_HUBS = {1, 2, 10}
PLATE = {"Hyderabad": ["TG 09", "TG 10", "TG 11", "TG 13"], "Warangal": ["TG 03"],
         "Visakhapatnam": ["AP 39"], "Vijayawada": ["AP 39"], "Tirupati": ["AP 39"]}

# ---------------------------------------------------------------- fare plans
FARE = {  # base, per_km, per_min, min_fare
    "Bike": (20, 6.0, 1.00, 25),
    "Auto": (30, 12.0, 1.00, 40),
    "Hatchback": (50, 14.0, 1.50, 80),
    "Sedan": (60, 16.0, 1.75, 100),
    "SUV": (80, 20.0, 2.00, 150),
}
VTYPES = list(FARE)
VTYPE_W = [12, 22, 28, 25, 13]
MODELS = {
    "Bike": ["Honda Activa", "TVS Jupiter", "Ather 450X"],
    "Auto": ["Bajaj RE", "Piaggio Ape"],
    "Hatchback": ["Maruti WagonR", "Hyundai i10", "Tata Tiago"],
    "Sedan": ["Maruti Dzire", "Honda Amaze", "Hyundai Aura"],
    "SUV": ["Toyota Innova", "Maruti Ertiga", "Mahindra XUV700"],
}
FUEL = {"Bike": ["Petrol", "EV"], "Auto": ["CNG"], "Hatchback": ["Petrol", "CNG", "EV"],
        "Sedan": ["CNG", "Petrol", "Diesel"], "SUV": ["Diesel", "Petrol"]}
SEATS = {"Bike": 1, "Auto": 3, "Hatchback": 4, "Sedan": 4, "SUV": 6}

FIRST_M = ["Sai", "Venkat", "Srinivas", "Ravi Teja", "Karthik", "Harsha", "Charan", "Naveen", "Pavan", "Mahesh",
           "Ajay", "Vamsi", "Praveen", "Rohith", "Krishna", "Abhishek", "Nikhil", "Sandeep", "Kiran", "Imran"]
FIRST_F = ["Lakshmi", "Sravani", "Keerthi", "Divya", "Sravya", "Anusha", "Harika", "Bhavana", "Swathi", "Pooja",
           "Sindhu", "Manasa", "Ramya", "Deepika", "Sahithi", "Mounika", "Tejaswini", "Ayesha", "Navya", "Priyanka"]
LAST = ["Reddy", "Rao", "Naidu", "Chowdary", "Varma", "Sharma", "Goud", "Yadav", "Raju", "Kumar", "Murthy",
        "Prasad", "Sastry", "Babu", "Shaik", "Mohammed", "Kamma", "Tummala", "Konda", "Gupta", "Vemula", "Peddi"]


def person(i):
    g = random.choice("MF")
    fn = random.choice(FIRST_M if g == "M" else FIRST_F)
    return f"{fn} {random.choice(LAST)}", g


def phone():
    return "9" + "".join(random.choice("0123456789") for _ in range(9))


# ---------------------------------------------------------------- customers
customers = []
for i in range(1, 401):
    name, g = person(i)
    if random.random() < 0.28:   # growth: ~28% of riders sign up during Jul-Oct 2026
        signup = date(2026, 7, 1) + timedelta(days=random.randint(0, 110))
    else:
        signup = date(2024, 1, 1) + timedelta(days=random.randint(0, 900))
    tier = random.choices(["Basic", "Plus", "Elite"], [70, 22, 8])[0]
    home = random.choices(range(1, NZ + 1), ZONE_W)[0]
    email = name.lower().replace(" ", ".") + f"{i}@example.com"
    # activity level drives how often they ride
    activity = random.choices([0.3, 1, 3, 7], [25, 40, 25, 10])[0]
    # ~18% of riders churn: they stop using the app at some point in Aug-Oct
    churn = date(2026, 8, 1) + timedelta(days=random.randint(0, 85)) if random.random() < 0.18 else None
    if churn and churn <= signup + timedelta(days=20):
        churn = None
    customers.append(dict(customer_id=i, full_name=name, gender=g, phone=phone(), email=email,
                          signup_date=signup, membership_tier=tier, home_zone_id=home, activity=activity,
                          churn=churn))

# ---------------------------------------------------------------- drivers + vehicles
drivers, vehicles = [], []
for i in range(1, 81):
    name, g = person(i)
    join = date(2022, 1, 1) + timedelta(days=random.randint(0, 1500))
    if join > date(2026, 6, 15):
        join = date(2026, 6, 15) - timedelta(days=random.randint(0, 100))
    quality = random.gauss(4.4, 0.3)  # latent driver quality -> ratings, cancellations
    if i <= 3 * len(CITY_ZONES):   # every city gets at least 3 drivers
        city = list(CITY_ZONES)[(i - 1) % len(CITY_ZONES)]
    else:
        city = random.choices(list(CITY_ZONES), [sum(ZONE_W[z - 1] for z in zs) for zs in CITY_ZONES.values()])[0]
    st = "TG" if ZONES[CITY_ZONES[city][0] - 1][3] == "Telangana" else "AP"
    drivers.append(dict(driver_id=i, full_name=name, gender=g, phone=phone(),
                        license_no=f"{st}{random.randint(10, 39):02d}{random.randint(2010, 2024)}{random.randint(1000000, 9999999)}",
                        join_date=join, status="Active", quality=quality, city=city))
    vt = random.choices(VTYPES, VTYPE_W)[0]
    vehicles.append(dict(vehicle_id=i, driver_id=i, vehicle_type=vt, model=random.choice(MODELS[vt]),
                         fuel_type=random.choice(FUEL[vt]), seats=SEATS[vt],
                         reg_no=f"{random.choice(PLATE[city])} {random.choice('ABCDEFGHJK')}{random.choice('ABCDEFGHJK')} {random.randint(1000, 9999)}",
                         is_active=1))
# a few drivers retired mid-period
for d in random.sample(drivers, 4):
    d["status"] = "Inactive"

drivers_by_city_type = {}
for v in vehicles:
    c_ = drivers[v["driver_id"] - 1]["city"]
    drivers_by_city_type.setdefault((c_, v["vehicle_type"]), []).append(v)

# ---------------------------------------------------------------- trips
HOUR_W = [3, 2, 1, 1, 1, 2, 4, 7, 11, 10, 7, 6, 6, 6, 6, 7, 8, 9, 11, 12, 10, 8, 6, 4]
# Telangana / Andhra Pradesh holidays that fall in the data period
HOLIDAYS = {date(2026, 8, 15), date(2026, 9, 14), date(2026, 10, 2), date(2026, 10, 11), date(2026, 10, 20)}
CANCEL_REASONS_C = ["Changed plans", "Driver too far", "Booked by mistake", "Found another ride"]
CANCEL_REASONS_D = ["Vehicle issue", "Customer unreachable", "Too far to pickup"]

cust_w = [c["activity"] for c in customers]
trips, payments, ratings = [], [], []
trip_id = 0
pay_id = 0
day = START
while day <= END:
    d = day.date()
    weekend = d.weekday() >= 5
    growth = 1 + 0.25 * ((d - START.date()).days / 122)  # business grows ~25% over 4 months
    # Vinayaka Chavithi (Sep 14) and Bathukamma -> Dasara (Oct 11-20) festival stretches
    festival = 1.35 if d in HOLIDAYS or date(2026, 9, 14) <= d <= date(2026, 9, 16) or date(2026, 10, 11) <= d <= date(2026, 10, 20) else 1.0
    rainy = 1.15 if d.month in (7, 8) and random.random() < 0.35 else 1.0  # monsoon days
    n = int(random.gauss(105, 9) * growth * festival * rainy * (1.12 if weekend else 1))
    hw = HOUR_W[:]
    if weekend:
        hw = [w * (1.8 if h in (0, 1, 22, 23) else 0.75 if h in (8, 9) else 1) for h, w in enumerate(hw)]
    for _ in range(n):
        trip_id += 1
        h = random.choices(range(24), hw)[0]
        req = datetime(d.year, d.month, d.day, h, random.randint(0, 59), random.randint(0, 59))
        cust = random.choices(customers, cust_w)[0]
        while cust["signup_date"] > d or (cust["churn"] and cust["churn"] <= d):
            cust = random.choices(customers, cust_w)[0]
        # riders mostly travel in their home city (5% are visiting another city)
        home_city = ZONES[cust["home_zone_id"] - 1][2]
        city = home_city if random.random() < 0.95 else random.choice(list(CITY_ZONES))
        zs = CITY_ZONES[city]
        zw = [ZONE_W[z - 1] for z in zs]
        if 7 <= h <= 10 and city == home_city and random.random() < 0.6:
            pz = cust["home_zone_id"]                       # morning commute: home -> office hub
            hubs = [z for z in zs if z in IT_HUBS or ZONES[z - 1][1] == "Commercial"]
            dz = random.choice(hubs) if hubs else random.choice(zs)
        else:
            pz = random.choices(zs, zw)[0]
            dz = random.choices(zs, zw)[0]
        if dz == pz:
            dz = random.choice([z for z in zs if z != pz])
        vt = random.choices(VTYPES, VTYPE_W)[0]
        pool = drivers_by_city_type.get((city, vt))
        if not pool:  # no driver of that type in this city -> take any type available there
            vt = random.choice([t for (c_, t) in drivers_by_city_type if c_ == city])
            pool = drivers_by_city_type[(city, vt)]
        veh = random.choice(pool)
        drv = drivers[veh["driver_id"] - 1]
        peak = h in (8, 9, 10, 18, 19, 20, 21)
        busy_zone = ZONES[pz - 1][4] >= 10
        surge = 1.0
        if peak:
            surge = random.choice([1.0, 1.2, 1.4, 1.6, 1.8]) if busy_zone else random.choice([1.0, 1.0, 1.2, 1.4])
        if festival > 1 and random.random() < 0.4:
            surge = max(surge, random.choice([1.5, 2.0]))
        if rainy > 1 and random.random() < 0.5:
            surge = max(surge, 1.5)
        wait = max(1, int(random.gauss(7 if peak else 5, 3)))
        # cancellation
        p_cancel = 0.07 + (0.07 if peak else 0) + (0.05 if wait > 10 else 0) + max(0, (4.3 - drv["quality"]) * 0.1)
        r = random.random()
        if r < p_cancel * 0.6:
            status, reason = "Cancelled-Customer", random.choice(CANCEL_REASONS_C)
        elif r < p_cancel * 0.9:
            status, reason = "Cancelled-Driver", random.choice(CANCEL_REASONS_D)
        elif r < p_cancel:
            status, reason = "No-Show", "Customer did not show up"
        else:
            status, reason = "Completed", None
        base_km = 3 + random.uniform(0, 9)
        if pz in AIRPORTS or dz in AIRPORTS:
            base_km += 14 if city == "Hyderabad" else 6  # RGI Airport is far from the city
        km = round(base_km * (0.7 if vt == "Bike" else 1), 1)
        speed = random.uniform(14, 22) if peak else random.uniform(20, 32)
        dur = max(4, int(km / speed * 60))
        pickup_t = req + timedelta(minutes=wait) if status == "Completed" else None
        drop_t = pickup_t + timedelta(minutes=dur) if pickup_t else None
        b, pk, pm, mn = FARE[vt]
        if status == "Completed":
            fare = max(mn, b + pk * km + pm * dur) * surge
            disc = round(fare * random.choice([0, 0, 0, 0, 0.1, 0.15, 0.2]), 2) if cust["membership_tier"] != "Basic" or random.random() < 0.15 else 0
            fare = round(fare - disc, 2)
            tip = random.choices([0, 10, 20, 50], [80, 10, 7, 3])[0]
        elif status == "No-Show":
            fare, disc, tip = 50.0, 0, 0  # no-show fee
        else:
            fare, disc, tip = None, 0, 0
        upd = (drop_t or req) + timedelta(minutes=random.randint(1, 30))
        t = dict(trip_id=trip_id, customer_id=cust["customer_id"], driver_id=drv["driver_id"],
                 vehicle_id=veh["vehicle_id"], pickup_zone_id=pz, drop_zone_id=dz, request_time=req,
                 pickup_time=pickup_t, drop_time=drop_t, distance_km=km if status == "Completed" else None,
                 duration_min=dur if status == "Completed" else None, wait_min=wait, surge_multiplier=surge,
                 status=status, cancel_reason=reason, fare_amount=fare, discount=disc, tip=tip, updated_at=upd)
        trips.append(t)
        if fare is not None:
            pay_id += 1
            method = random.choices(["UPI", "Cash", "Card", "Wallet"], [50, 20, 15, 15])[0]
            if status == "No-Show":
                method = random.choice(["UPI", "Card", "Wallet"])
            payments.append(dict(payment_id=pay_id, trip_id=trip_id, method=method,
                                 amount=round(fare + tip, 2), paid_at=upd, status="Success"))
        if status == "Completed" and random.random() < 0.85:
            dr = min(5, max(1, round(random.gauss(drv["quality"], 0.6))))
            cr = min(5, max(1, round(random.gauss(4.5, 0.6))))
            ratings.append(dict(trip_id=trip_id, driver_rating=dr, customer_rating=cr, rated_at=upd))
    day += timedelta(days=1)

# ---------------------------------------------------------------- inject dirty data (DQ test cases)
completed = [t for t in trips if t["status"] == "Completed"]
dirty = random.sample(completed, 40)
for k, t in enumerate(dirty):
    kind = k % 4
    if kind == 0:
        t["distance_km"] = -abs(t["distance_km"])              # negative distance
    elif kind == 1:
        t["drop_time"] = t["pickup_time"] - timedelta(minutes=5)  # drop before pickup
    elif kind == 2:
        t["distance_km"] = 0.0                                  # zero-km completed trip
    else:
        t["fare_amount"] = None                                 # completed but fare missing
# fare glitches: 8 clean completed trips billed ~4-5x the normal fare (caught by the anomaly query)
for t in random.sample([t for t in completed if t not in dirty and t["distance_km"] >= 5], 8):
    t["fare_amount"] = round(t["fare_amount"] * random.uniform(4, 5), 2)
    for p_ in payments:
        if p_["trip_id"] == t["trip_id"]:
            p_["amount"] = round(t["fare_amount"] + t["tip"], 2)
# out-of-range ratings (soft rule: nulled, not rejected)
for r_ in random.sample(ratings, 15):
    r_["driver_rating"] = random.choice([0, 6, 7])


# ---------------------------------------------------------------- writers
def lit(v):
    if v is None:
        return "NULL"
    if isinstance(v, (int, float)):
        return repr(v) if isinstance(v, float) else str(v)
    if isinstance(v, datetime):
        return "'" + v.strftime("%Y-%m-%d %H:%M:%S") + "'"
    if isinstance(v, date):
        return "'" + v.isoformat() + "'"
    return "'" + str(v).replace("'", "''") + "'"


def inserts(f, table, cols, rows, chunk=500):
    for i in range(0, len(rows), chunk):
        part = rows[i:i + chunk]
        f.write(f"INSERT INTO {table} ({', '.join(cols)}) VALUES\n")
        f.write(",\n".join("(" + ", ".join(lit(r[c]) for c in cols) + ")" for r in part))
        f.write(";\n")


def to_csv(name, cols, rows):
    with open(os.path.join(CSV_DIR, name), "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(cols)
        for r in rows:
            w.writerow(["" if r[c] is None else r[c] for c in cols])


zone_rows = [dict(zone_id=i + 1, zone_name=z[0], area_type=z[1], city=z[2], state=z[3]) for i, z in enumerate(ZONES)]
fare_rows = [dict(vehicle_type=k, base_fare=v[0], per_km=v[1], per_min=v[2], min_fare=v[3]) for k, v in FARE.items()]
for c in customers:
    c["updated_at"] = datetime(2026, 6, 30, 23, 0)
for d_ in drivers:
    d_["updated_at"] = datetime(2026, 6, 30, 23, 0)
for v in vehicles:
    v["updated_at"] = datetime(2026, 6, 30, 23, 0)

SPEC = [
    ("city_zone", ["zone_id", "zone_name", "area_type", "city", "state"], zone_rows),
    ("fare_plan", ["vehicle_type", "base_fare", "per_km", "per_min", "min_fare"], fare_rows),
    ("customer", ["customer_id", "full_name", "gender", "phone", "email", "signup_date", "membership_tier",
                  "home_zone_id", "updated_at"], customers),
    ("driver", ["driver_id", "full_name", "gender", "phone", "license_no", "join_date", "status", "updated_at"], drivers),
    ("vehicle", ["vehicle_id", "driver_id", "reg_no", "vehicle_type", "model", "fuel_type", "seats", "is_active",
                 "updated_at"], vehicles),
    ("trip", ["trip_id", "customer_id", "driver_id", "vehicle_id", "pickup_zone_id", "drop_zone_id", "request_time",
              "pickup_time", "drop_time", "distance_km", "duration_min", "wait_min", "surge_multiplier", "status",
              "cancel_reason", "fare_amount", "discount", "tip", "updated_at"], trips),
    ("payment", ["payment_id", "trip_id", "method", "amount", "paid_at", "status"], payments),
    ("rating", ["trip_id", "driver_rating", "customer_rating", "rated_at"], ratings),
]

os.makedirs(CSV_DIR, exist_ok=True)
with open(SQL_OUT, "w") as f:
    f.write("-- =====================================================================\n")
    f.write("-- 02_oltp_seed_data.sql  (GENERATED by tools/generate_data.py - do not edit)\n")
    f.write(f"-- {len(customers)} customers, {len(drivers)} drivers, {len(trips)} trips, "
            f"{len(payments)} payments, {len(ratings)} ratings\n")
    f.write("-- Period: 2026-07-01 .. 2026-10-31. Includes 40 dirty trips, 15 bad ratings, 8 fare glitches.\n")
    f.write("-- =====================================================================\n")
    f.write("USE ride_oltp;\nSET FOREIGN_KEY_CHECKS = 0;\nSET autocommit = 0;\n")
    f.write("SET @seed_load = 1;  -- tells audit triggers to stay quiet during the bulk load\n")
    for table, cols, rows in SPEC:
        f.write(f"\n-- {table}: {len(rows)} rows\n")
        inserts(f, table, cols, rows)
        to_csv(f"{table}.csv", cols, rows)
    f.write("\nCOMMIT;\nSET autocommit = 1;\nSET FOREIGN_KEY_CHECKS = 1;\nSET @seed_load = NULL;\n")

print(f"customers={len(customers)} drivers={len(drivers)} trips={len(trips)} payments={len(payments)} "
      f"ratings={len(ratings)}")
print("status mix:", {s: sum(1 for t in trips if t['status'] == s) for s in
                      ["Completed", "Cancelled-Customer", "Cancelled-Driver", "No-Show"]})

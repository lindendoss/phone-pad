#!/usr/bin/env python3
"""Meticulous closed-loop hillclimbing analyzer for PhonePad + AirPods Pro."""
from __future__ import annotations

import argparse
import datetime
import json
import math
import statistics
import urllib.request
from pathlib import Path

REC_DIR = Path(__file__).resolve().parent / "recordings"
HISTORY_LOG = REC_DIR / "hillclimb_log.jsonl"


def pick_file(arg: str | None) -> Path:
    if arg:
        return Path(arg)
    files = sorted(REC_DIR.glob("session-*.jsonl"))
    if not files:
        raise SystemExit(f"No recordings found in {REC_DIR}. Tap 'Rec' in PhonePad first.")
    return files[-1]


def pct(vals: list[float], p: float) -> float:
    s = sorted(vals)
    return s[min(len(s) - 1, max(0, int(len(s) * p)))]


def clamp(v: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, v))


def main() -> None:
    parser = argparse.ArgumentParser(description="Analyze PhonePad telemetry and hillclimb tuning parameters.")
    parser.add_argument("file", nargs="?", help="Path to session-*.jsonl (defaults to latest)")
    parser.add_argument("--apply", action="store_true", help="Push recommended hillclimb patch live to iPhone via /tune")
    args = parser.parse_args()

    path = pick_file(args.file)
    samples: list[dict] = []
    ap_samples: list[dict] = []
    events: dict[str, int] = {}

    dts: list[float] = []
    pings: list[float] = []
    yaw_rates: list[float] = []
    yaw_signed: list[float] = []
    pitch_rates: list[float] = []
    accel_mags: list[float] = []
    vert_gs: list[float] = []
    horiz_gs: list[float] = []
    hop_gs: list[float] = []
    roll_degs: list[float] = []
    upright_vals: list[float] = []
    flick_gs: list[float] = []
    yaw_reversals = 0
    prev_yaw_sign = 0
    stick_zones: dict[str, int] = {}

    radii_normal: list[float] = []
    radii_jump: list[float] = []
    squish_normal: list[float] = []
    squish_jump: list[float] = []
    left_xy: list[tuple[float, float]] = []
    right_xy: list[tuple[float, float]] = []
    edge_clips = 0

    ap_yaw_deg: list[float] = []
    ap_pitch_deg: list[float] = []
    ap_roll_deg: list[float] = []
    ap_pitch_rates: list[float] = []
    ap_yaw_rates: list[float] = []

    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind = row.get("k")
        if kind == "ev":
            name = row.get("name", "unknown")
            events[name] = events.get(name, 0) + 1
            if name in ("firm_jump", "firm_squish_jump"):
                if row.get("r"):
                    radii_jump.append(float(row["r"]))
                if row.get("dr"):
                    squish_jump.append(float(row["dr"]))
            elif name == "flick_reload":
                gval = row.get("ah", row.get("g"))
                if gval is not None:
                    flick_gs.append(float(gval))
            elif name == "hop_jump" and "av" in row:
                hop_gs.append(float(row["av"]))
        elif kind == "ap":
            ap_samples.append(row)
            ap_yaw_deg.append(float(row.get("dy", 0.0)))
            ap_pitch_deg.append(float(row.get("dp", 0.0)))
            ap_roll_deg.append(float(row.get("dr", 0.0)))
            ap_pitch_rates.append(abs(float(row.get("rx", 0.0))))
            ap_yaw_rates.append(abs(float(row.get("rz", 0.0))))
        elif kind == "s":
            samples.append(row)
            if row.get("dt", 0) > 0:
                dts.append(float(row["dt"]))
            if row.get("p") is not None:
                pings.append(float(row["p"]))
            yr = float(row.get("yr", 0.0))
            pr = float(row.get("pr", 0.0))
            yaw_rates.append(abs(yr))
            yaw_signed.append(yr)
            pitch_rates.append(abs(pr))
            if "am" in row:
                accel_mags.append(float(row["am"]))
            if "av" in row:
                vert_gs.append(float(row["av"]))
            if "ah" in row:
                horiz_gs.append(float(row["ah"]))
            if "rd" in row:
                roll_degs.append(abs(float(row["rd"])))
            if "gz" in row:
                gz = float(row["gz"])
                upright_vals.append(math.sqrt(max(0.0, 1.0 - gz * gz)))
            if abs(yr) > 0.25:
                s = 1 if yr > 0 else -1
                if prev_yaw_sign and s != prev_yaw_sign:
                    yaw_reversals += 1
                prev_yaw_sign = s
            z = row.get("z", "idle")
            stick_zones[z] = stick_zones.get(z, 0) + 1
            if row.get("r", 0) > 0:
                radii_normal.append(float(row["r"]))
            if row.get("dr", 0) > 0:
                squish_normal.append(float(row["dr"]))
            if "lx" in row and "ly" in row:
                lx, ly = float(row["lx"]), float(row["ly"])
                left_xy.append((lx, ly))
                if lx < 0.06 or lx > 0.94 or ly < 0.06 or ly > 0.94:
                    edge_clips += 1
            if "rxp" in row and "ryp" in row:
                rxp, ryp = float(row["rxp"]), float(row["ryp"])
                right_xy.append((rxp, ryp))
                if rxp < 0.06 or rxp > 0.94 or ryp < 0.06 or ryp > 0.94:
                    edge_clips += 1
            if "hdy" in row:
                ap_samples.append(row)
                ap_yaw_deg.append(float(row.get("hdy", 0.0)))
                ap_pitch_deg.append(float(row.get("hdp", 0.0)))
                ap_roll_deg.append(float(row.get("hdr", 0.0)))
                ap_pitch_rates.append(abs(float(row.get("hrx", 0.0))))
                ap_yaw_rates.append(abs(float(row.get("hrz", 0.0))))

    dur_s = (
        max(0.1, (samples[-1]["t"] - samples[0]["t"]) / 1000.0)
        if len(samples) >= 2 and "t" in samples[0] and "t" in samples[-1]
        else max(0.1, len(samples) / 60.0)
    )

    # --- Quantitative Hillclimbing Objective Scores (0-100 each) ---
    patch: dict[str, float] = {}
    notes: list[str] = []

    # 1. Aim Stability Score
    quiet_yaw = [v for v in yaw_rates if v < 0.15]
    rms_quiet = math.sqrt(sum(v * v for v in quiet_yaw) / len(quiet_yaw)) if quiet_yaw else 0.015
    rev_per_min = yaw_reversals / max(dur_s / 60.0, 0.05)
    jerks = [abs(yaw_signed[i] - yaw_signed[i - 1]) for i in range(1, len(yaw_signed))]
    p95_jerk = pct(jerks, 0.95) if jerks else 0.0
    aim_score = clamp(100.0 - max(0.0, (rev_per_min - 18.0) * 1.4) - max(0.0, (rms_quiet - 0.020) * 800.0) - max(0.0, (p95_jerk - 0.25) * 35.0), 0.0, 100.0)

    if rms_quiet > 0.014:
        patch["tremorFloor"] = round(clamp(rms_quiet * 1.35, 0.012, 0.065), 3)
    if rev_per_min > 32:
        patch["gyroYawRWS"] = 2.2
        notes.append(f"Yaw reversals high ({rev_per_min:.0f}/min) -> dial gyroYawRWS down slightly for cleaner stops.")
    elif rev_per_min < 8 and yaw_rates and pct(yaw_rates, 0.95) > 1.8:
        patch["gyroYawRWS"] = 3.0
        notes.append("Very crisp stops with high sweep speed -> can raise gyroYawRWS slightly for faster 180s.")

    # 2. Ergonomic Reach Score
    total_touch = len(left_xy) + len(right_xy)
    clip_pct = (edge_clips * 100.0 / total_touch) if total_touch else 0.0
    ergo_score = clamp(100.0 - clip_pct * 3.0, 0.0, 100.0)
    if clip_pct > 6.0:
        notes.append(f"Thumbs clipped pad edges {clip_pct:.1f}% of time -> consider shifting anchor comfort margin.")

    # 3. Gesture Precision / Signal-to-Noise Score
    gesture_score = 90.0
    if radii_normal:
        med_r = statistics.median(radii_normal)
        p90_r = pct(radii_normal, 0.90)
        patch["thumbBaselineRadius"] = round(med_r, 1)
        if radii_jump:
            med_j = statistics.median(radii_jump)
            gap = med_j - p90_r
            gesture_score = clamp(70.0 + gap * 5.0, 40.0, 100.0)
            patch["firmPressDeltaPt"] = round(clamp((med_j - med_r) * 0.65, 3.5, 12.0), 1)
            notes.append(f"Thumb baseline={med_r:.1f}pt, jump={med_j:.1f}pt -> tuned firmPressDeltaPt=+{patch['firmPressDeltaPt']}pt.")
        else:
            patch["firmPressDeltaPt"] = round(clamp((p90_r - med_r) * 1.45 + 2.5, 4.0, 11.0), 1)
    if squish_normal:
        p99_dr = pct(squish_normal, 0.99)
        patch["squishRateThreshold"] = round(clamp(p99_dr * 1.25, 35.0, 95.0), 0)
    if vert_gs:
        p99_av = pct(vert_gs, 0.99)
        if hop_gs:
            med_h = statistics.median(hop_gs)
            patch["hopJumpThresholdG"] = round(clamp((p99_av + med_h) * 0.48, 0.50, 1.50), 2)
            notes.append(f"Hop Jump peaks median={med_h:.2f}g vs resting p99={p99_av:.2f}g -> hopJumpThresholdG={patch['hopJumpThresholdG']:.2f}g.")
        elif p99_av > 0.65:
            patch["hopJumpThresholdG"] = round(clamp(p99_av + 0.20, 0.60, 1.50), 2)
    if horiz_gs or accel_mags:
        src_h = horiz_gs if horiz_gs else accel_mags
        p99_h = pct(src_h, 0.99)
        if flick_gs:
            med_f = statistics.median(flick_gs)
            patch["flickThresholdG"] = round(clamp((p99_h + med_f) * 0.5, 1.05, 2.5), 2)
        elif p99_h > 1.15:
            patch["flickThresholdG"] = round(clamp(p99_h + 0.25, 1.20, 2.5), 2)
    if roll_degs:
        p95_roll = pct(roll_degs, 0.95)
        if p95_roll > 17.0:
            patch["rollActionDeg"] = round(clamp(p95_roll + 5.0, 18.0, 32.0), 0)
            notes.append(f"Natural wrist roll p95={p95_roll:.1f}° -> set Cover lean trigger to {patch['rollActionDeg']:.0f}° to prevent false leans.")

    # 4. Latency & Cadence Score
    p95_ping = pct(pings, 0.95) if pings else 1.0
    imu_hz = (1.0 / pct(dts, 0.5)) if dts else 120.0
    transport_score = clamp(100.0 - max(0.0, (p95_ping - 3.0) * 4.0) - max(0.0, (115.0 - imu_hz) * 0.8), 0.0, 100.0)

    composite = round(0.40 * aim_score + 0.25 * gesture_score + 0.20 * ergo_score + 0.15 * transport_score, 1)

    print(f"=== PhonePad Hillclimbing Report: {path.name} ===")
    print(f"Duration: {dur_s:.1f}s | Phone: {len(samples)} ({len(samples)/dur_s:.0f} Hz) | AirPods: {len(ap_samples)}")
    print(f"COMPOSITE SCORE: {composite:.1f}/100  (Aim={aim_score:.0f} · Gestures={gesture_score:.0f} · Ergo={ergo_score:.0f} · Latency={transport_score:.0f})")
    if pings:
        print(f"USB/WS Latency: p50={pct(pings,0.5):.1f} ms, p95={p95_ping:.1f} ms | IMU: {imu_hz:.0f} Hz")
    if yaw_rates:
        print(f"Phone Gyro: quiet_rms={rms_quiet:.3f} rad/s, yaw_p95={pct(yaw_rates,0.95):.2f}, pitch_p95={pct(pitch_rates,0.95):.2f}, reversals={rev_per_min:.1f}/min")
    if upright_vals:
        print(f"Holding Posture: uprightFactor median={statistics.median(upright_vals):.2f} (0=flat, 1=vertical) | roll_p95={pct(roll_degs,0.95) if roll_degs else 0:.1f}°")
    if left_xy:
        print(f"Left Thumb Centroid (0..1): ({statistics.median(p[0] for p in left_xy):.2f}, {statistics.median(p[1] for p in left_xy):.2f}) | Edge clips: {clip_pct:.1f}%")
    if right_xy:
        print(f"Right Thumb Centroid (0..1): ({statistics.median(p[0] for p in right_xy):.2f}, {statistics.median(p[1] for p in right_xy):.2f})")
    if stick_zones:
        tot = sum(stick_zones.values())
        print("Stick Zones:", ", ".join(f"{k}={v*100/tot:.0f}%" for k, v in sorted(stick_zones.items(), key=lambda kv: -kv[1])))
    if ap_samples:
        print(f"AirPods Head IMU: yaw=[{min(ap_yaw_deg):.0f}..{max(ap_yaw_deg):.0f}]°, pitch=[{min(ap_pitch_deg):.0f}..{max(ap_pitch_deg):.0f}]°, roll=[{min(ap_roll_deg):.0f}..{max(ap_roll_deg):.0f}]°")
    if events:
        print("Events:", json.dumps(events, sort_keys=True))
    if notes:
        print("\nDiagnosis:")
        for n in notes:
            print(f"  - {n}")
    print("\nComputed Hillclimb Patch:", json.dumps(patch, sort_keys=True))

    # Append to hillclimb history log to track progress across iterations
    REC_DIR.mkdir(parents=True, exist_ok=True)
    prev_score = None
    if HISTORY_LOG.is_file():
        lines = [ln for ln in HISTORY_LOG.read_text(encoding="utf-8").splitlines() if ln.strip()]
        if lines:
            try:
                prev_score = json.loads(lines[-1]).get("composite")
            except Exception:
                pass
    entry = {
        "ts": datetime.datetime.now().isoformat(timespec="seconds"),
        "session": path.name,
        "composite": composite,
        "subscores": {"aim": round(aim_score, 1), "gestures": round(gesture_score, 1), "ergo": round(ergo_score, 1), "transport": round(transport_score, 1)},
        "patch": patch,
    }
    with HISTORY_LOG.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry) + "\n")
    if prev_score is not None:
        print(f"Hillclimb Delta vs Previous Trial: {composite - prev_score:+.1f} pts ({prev_score:.1f} -> {composite:.1f})")

    if args.apply and patch:
        req = urllib.request.Request(
            "http://127.0.0.1:8444/tune",
            data=json.dumps(patch).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=3.0) as resp:
            print("Live Push Result:", resp.read().decode("utf-8"))


if __name__ == "__main__":
    main()

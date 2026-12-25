#!/usr/bin/env python3
"""Draw the DankRelay mark and compile it with Xcode's icon tools.

A D with a pointer cut out of it (the desktop), relayed as two glass copies
behind it. Run this only after changing the mark: the compiled files are
committed, so build.sh needs no Xcode.
"""
import json, pathlib, shutil, subprocess, tempfile

HERE = pathlib.Path(__file__).resolve().parent
ICON = HERE / "AppIcon.icon"
LEFT, CY, R, STRAIGHT, CORNER, STEP = 228, 512, 260, 136, 72, 86
# Pointer outline, relative to its tip.
POINTER = [(0, 0), (0, 258), (59, 203), (98, 292), (145, 271), (106, 184), (187, 184)]
TIP = (336, 372)


def svg(body):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" '
            f'viewBox="0 0 1024 1024">{body}</svg>\n')


def desktop(extra):
    x, bowl, t, b, k = LEFT, LEFT + STRAIGHT + extra, CY - R, CY + R, CORNER
    pointer = "L".join(f"{TIP[0]+px} {TIP[1]+py}" for px, py in POINTER)
    return (f'<path fill="#fff" fill-rule="evenodd" d="M{x+k} {t}H{bowl}'
            f'A{R} {R} 0 0 1 {bowl} {b}H{x+k}A{k} {k} 0 0 1 {x} {b-k}V{t+k}'
            f'A{k} {k} 0 0 1 {x+k} {t}ZM{pointer}Z"/>')


def main():
    assets = ICON / "Assets"
    assets.mkdir(parents=True, exist_ok=True)
    for i, name in enumerate(("desktop", "relay-near", "relay-far")):
        (assets / f"{name}.svg").write_text(svg(desktop(i * STEP)))

    def group(name, fill, shadow, translucency):
        return {"layers": [{"image-name": f"{name}.svg", "name": name, "glass": True, "fill": fill}],
                "shadow": {"kind": "neutral", "opacity": shadow},
                "translucency": {"enabled": translucency > 0, "value": translucency}}

    def gradient(top, bottom):
        return {"linear-gradient": [f"srgb:{top},1.00000", f"srgb:{bottom},1.00000"],
                "orientation": {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 1}}}

    (ICON / "icon.json").write_text(json.dumps({
        "fill": gradient("0.09412,0.16078,0.27059", "0.01569,0.03137,0.07059"),
        "groups": [
            group("desktop", {"solid": "srgb:1.00000,1.00000,1.00000,1.00000"}, 0.5, 0),
            group("relay-near", gradient("0.32941,0.96863,0.80392", "0.07843,0.74118,0.72157"), 0, 0.2),
            group("relay-far", gradient("0.22353,0.66667,1.00000", "0.16078,0.38039,0.94118"), 0, 0.35),
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }, indent=2) + "\n")

    with tempfile.TemporaryDirectory() as out:
        subprocess.run(["xcrun", "actool", str(ICON), "--compile", out, "--app-icon", "AppIcon",
                        "--platform", "macosx", "--minimum-deployment-target", "14.0",
                        "--output-partial-info-plist", out + "/partial.plist",
                        "--output-format", "human-readable-text"], check=True)
        dest = HERE / "icon"
        dest.mkdir(exist_ok=True)
        for name in ("Assets.car", "AppIcon.icns"):
            shutil.copy(pathlib.Path(out) / name, dest / name)


main()

#!/usr/bin/env python3
import glob
import json
import os
import time


def main() -> None:
    home = os.path.expanduser("~")
    strata_base = os.path.join(home, "ai", "Strata")
    strata_data = os.path.join(home, "ai", "Strata-data")

    settings_dir = os.path.join(home, ".config", "strata")
    os.makedirs(settings_dir, exist_ok=True)
    settings_path = os.path.join(settings_dir, "settings.json")

    settings_cfg = {
        "data_dir": strata_data,
        "installs": [os.path.join(strata_base, "terminal")],
        "data_dir_at": time.time(),
    }
    with open(settings_path, "w", encoding="utf-8") as f:
        json.dump(settings_cfg, f, indent=2)
    print(f"Updated {settings_path}")

    vision_cfg = {
        "exe": os.path.join(strata_base, "terminal", "engine", "strata-vision"),
        "mmproj": os.path.join(strata_data, "models", "IQ3_XXS", "mmproj-F16.gguf"),
        "model": os.path.join(
            strata_data,
            "models",
            "IQ3_XXS",
            "Qwen3.8-Flash-Next-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf",
        ),
        "gpu": False,
    }

    patterns = [
        os.path.join(strata_base, "terminal", "*.json"),
        os.path.join(home, ".local", "share", "io.strata.manager", "imports", "*", "*.json"),
    ]
    files = []
    for pattern in patterns:
        files.extend(glob.glob(pattern))

    for path in files:
        try:
            with open(path, encoding="utf-8") as f:
                cfg = json.load(f)
        except Exception as exc:
            print(f"Skipped {path}: {exc}")
            continue

        if isinstance(cfg, dict) and "args" in cfg:
            cfg["gpu"] = [0, 1]
            cfg["gpus_asked"] = True
            cfg["vision"] = vision_cfg
            if "--vision" not in cfg["args"]:
                cfg["args"].append("--vision")
            with open(path, "w", encoding="utf-8") as f:
                json.dump(cfg, f, indent=2, ensure_ascii=False)
            print(f"Patched {path}")


if __name__ == "__main__":
    main()

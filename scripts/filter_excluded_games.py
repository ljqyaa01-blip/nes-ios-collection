import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
excluded_path = root / "excluded_games.txt"
excluded = {
    line.strip().upper()
    for line in excluded_path.read_text(encoding="utf-8").splitlines()
    if line.strip() and not line.lstrip().startswith("#")
}
manifest_path = root / "roms" / "roms.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
games = manifest.get("games", [])
kept = []

for game in games:
    game_id = str(game.get("id", "")).upper()
    if game_id not in excluded:
        kept.append(game)
        continue
    rom_path = root / "roms" / str(game.get("file", ""))
    rom_path.unlink(missing_ok=True)
    (root / "app" / "frames" / f"{game_id.lower()}.png").unlink(missing_ok=True)

manifest_path.write_text(
    json.dumps({"games": kept}, ensure_ascii=False, indent=2) + "\n",
    encoding="utf-8",
)

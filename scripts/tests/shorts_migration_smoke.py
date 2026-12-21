"""Run with the migrated shorts venv. Generates an isolated, unpublished clip."""
import json
from pathlib import Path
import subprocess
import tempfile

from polymarket_shorts.render import find_font, render_video
from polymarket_shorts.scenario import Scene, Scenario
from polymarket_shorts.tts import Word

work = Path(tempfile.mkdtemp(prefix="shorts-migration-"))
audio = work / "audio.wav"
subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
                "-i", "sine=frequency=440:duration=2", str(audio)], check=True)
scene = Scene("consensus", "서버 이관 검증", "MIGRATION TEST", "한글 영상 생성 확인", "영상 검증")
scenario = Scenario("2026-11-27", "migration-smoke", "2026-11-27T00:00:00Z", (scene,))
output = work / "smoke.mp4"
duration = render_video(scenario, audio_path=audio,
                        scene_words=[[Word(0.0, 0.8, "영상"), Word(0.9, 1.8, "검증")]],
                        output_path=output, work_dir=work, font_path=find_font(),
                        blender_bin="/usr/local/bin/blender", ffprobe_bin="/usr/bin/ffprobe")
probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_name,width,height",
                        "-of", "json", str(output)], capture_output=True, text=True, check=True)
streams = json.loads(probe.stdout)["streams"]
assert any(s.get("width") == 1080 and s.get("height") == 1920 and s.get("codec_name") == "h264" for s in streams)
assert any(s.get("codec_name") == "aac" for s in streams)
print(json.dumps({"render_ok": True, "duration": duration, "bytes": output.stat().st_size,
                  "output": str(output), "streams": streams}, ensure_ascii=False))

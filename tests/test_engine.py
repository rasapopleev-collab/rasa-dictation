"""Стенд движка: стоп во время прогрева моделей не теряет речь и даёт событие stop.

Запуск (HOME — песочница, чтобы лог и сессии не легли в живые папки):
    HOME=/tmp/x HF_HUB_OFFLINE=1 <venv>/bin/python tests/test_engine.py engine/
Микрофон не открывается: поток подменён, звук — engine/selftest.wav.
"""
import json
import shutil
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path

import numpy as np

src = Path(sys.argv[1]).resolve()
work = Path(tempfile.mkdtemp())
for f in ("dictated.py", "playback_gate.py", "config.json", "selftest.wav"):
    shutil.copy(src / f, work / f)
sys.path.insert(0, str(work))
import dictated  # noqa: E402

events: list[dict] = []
got_stop = threading.Event()


def fake_emit(ev, **kw):
    events.append({"ev": ev, **kw})
    if ev == "stop":
        got_stop.set()


dictated.emit = fake_emit

with wave.open(str(work / "selftest.wav"), "rb") as w:
    pcm = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
pcm = np.concatenate([pcm, np.zeros(dictated.SAMPLE_RATE, dtype=np.float32)])  # хвост тишины


class FakeStream:
    """Вместо микрофона: сразу отдаёт всю фразу кусками по 512."""

    def __init__(self, callback, blocksize, **_):
        self.cb, self.n = callback, blocksize

    def start(self):
        for i in range(0, len(pcm) - self.n, self.n):
            self.cb(pcm[i:i + self.n].reshape(-1, 1), self.n, None, None)

    def stop(self):
        pass

    def close(self):
        pass


import sounddevice as sd  # noqa: E402

sd.InputStream = FakeStream
eng = dictated.Engine()
eng.device_chain = lambda: [(0, "стенд")]
eng.cfg = dictated.load_config()
eng.cfg["sound"] = False

fails = 0


def check(name, ok):
    global fails
    print(("OK   " if ok else "FAIL ") + name)
    fails += 0 if ok else 1


# холодный старт: моделей нет → warming; стоп сразу, пока модели грузятся
assert eng.asr is None
eng.start()
time.sleep(0.3)
check("старт с холодными моделями шлёт warming", any(e["ev"] == "warming" for e in events))
eng.stop("toggle")
check("событие stop пришло", got_stop.wait(timeout=180))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("речь, сказанная во время прогрева, распознана", "роверк" in stop.get("text", ""))
check("после стопа движок не пишет", eng.recording is False)

# второй прогон: модели тёплые, обычный путь не сломан
events.clear(); got_stop.clear()
eng.start()
time.sleep(1.5)
eng.stop("toggle")
check("тёплый прогон: stop пришёл", got_stop.wait(timeout=60))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("тёплый прогон: текст распознан", "роверк" in stop.get("text", ""))
print(json.dumps({"stop_text": stop.get("text", "")}, ensure_ascii=False))

# микрофон отвалился: звук не идёт → замены нет → стоп сам, без тапа
class DeadStream(FakeStream):
    def start(self):
        pass


sd.InputStream = DeadStream
events.clear(); got_stop.clear()
t0 = time.time()
eng.start()
check("звук не идёт: стоп пришёл сам", got_stop.wait(timeout=15))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("звук не идёт: причина nodevice, за ~3 с", stop.get("reason") == "nodevice" and time.time() - t0 < 10)

# сбой внутри разбора: Hammerspoon всё равно получает stop
sd.InputStream = FakeStream
events.clear(); got_stop.clear()
real_vad = eng.vad
eng.vad = lambda chunk: (_ for _ in ()).throw(RuntimeError("стенд: сбой VAD"))
eng.vad.reset = lambda: None
eng.start()
check("сбой разбора: stop пришёл", got_stop.wait(timeout=15))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("сбой разбора: причина crash", stop.get("reason") == "crash")
eng.vad = real_vad


class LiveStream(FakeStream):
    """Как живой микрофон: звук идёт в реальном времени своим потоком."""

    def start(self):
        self.on = True

        def run():
            for i in range(0, len(pcm) - self.n, self.n):
                if not self.on:
                    return
                self.cb(pcm[i:i + self.n].reshape(-1, 1), self.n, None, None)
                time.sleep(self.n / dictated.SAMPLE_RATE)

        threading.Thread(target=run, daemon=True).start()

    def stop(self):
        self.on = False


# стоп во время прогрева: сказанное ПОСЛЕ стопа не попадает в текст
sd.InputStream = LiveStream
cold = dictated.Engine()
cold.device_chain = lambda: [(0, "стенд")]
cold.cfg = dictated.load_config(); cold.cfg["sound"] = False
events.clear(); got_stop.clear()
cold.start()
time.sleep(1.0)                       # «Проверка связи…» — дальше уже после стопа
cold.stop("toggle")
check("холодный стоп на 1 с: stop пришёл", got_stop.wait(timeout=180))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("сказанное после стопа не попало в текст", "работает" not in stop.get("text", ""))
print(json.dumps({"cold_stop_text": stop.get("text", "")}, ensure_ascii=False))

# демон принимает команды, пока модели грузятся (вход/пробуждение → тап сразу)
import os  # noqa: E402

dictated.Engine.device_chain = lambda self: [(0, "стенд")]
# загрузка моделей длится 5 с (сон отпускает GIL): старый движок держал бы команды
# все 5 с, новый обязан принять start сразу — тест различает их без гонок
_real_load = dictated.Engine._load_models
def _slow_load(self):
    time.sleep(5)
    _real_load(self)
dictated.Engine._load_models = _slow_load
rfd, wfd = os.pipe()
sys.stdin = os.fdopen(rfd, "r")
events.clear(); got_stop.clear()
th = threading.Thread(target=dictated.main, daemon=True)
t0 = time.time()
th.start()
os.write(wfd, b"start\n")
for _ in range(50):
    if any(e["ev"] == "start" for e in events):
        break
    time.sleep(0.05)
t_start = time.time() - t0
check(f"start принят во время загрузки моделей ({t_start:.1f} с)", t_start < 1.5)
time.sleep(9.0)
os.write(wfd, b"stop\nquit\n")
check("свежий демон: stop пришёл", got_stop.wait(timeout=180))
stop = next((e for e in events if e["ev"] == "stop"), {})
check("свежий демон: фраза с первых секунд распознана", "роверк" in stop.get("text", ""))
shutil.rmtree(work, ignore_errors=True)
print("ВСЕ ЗЕЛЁНЫЕ" if fails == 0 else f"ПРОВАЛОВ: {fails}")
sys.exit(1 if fails else 0)

#!/usr/bin/env python3
"""
Диктовка RASA — фоновый демон записи и распознавания речи.
Кит диктовки RASA (ноутбук, правый ⌥), 22.07.2026.

Зачем: встроенная диктовка VS Code живёт внутри окна редактора и умирает,
как только фокус уходит в Finder. Облачные (SuperWhisper и подобные) молчат
и теряют получасовую надиктовку. Этот демон пишет микрофон отдельным
процессом, распознаёт локально и НИЧЕГО не держит в одной памяти.

Три контура сохранности — текст не может пропасть:
  1) каждый распознанный кусок сразу дописывается в sessions/<стамп>.txt (fsync);
  2) сырое аудио сессии пишется в sessions/<стамп>.wav — можно перераспознать;
  3) итог отдаётся наружу событием stop и вставляется в поле ввода.

Что внутри (100% локально, в сеть не ходит):
  silero-VAD (ONNX)      — режет речь от тишины;
  GigaAM v3 e2e RNNT     — русский, WER ~0.9%, пунктуация своя.

Протокол (Hammerspoon держит демон и читает stdout построчно):
  вход  stdin  — команды: start | stop | toggle | status | quit
  выход stdout — события JSON-строками:
      {"ev":"ready"}                              модели подняты
      {"ev":"start","file":"...txt"}              запись пошла, файл сессии
      {"ev":"speech"}                             снова слышу голос
      {"ev":"partial","text":...,"tail":...}      кусок распознан и записан
      {"ev":"silence","idle":6.2,"left":11.8}     молчание N сек, до стопа M
      {"ev":"stop","text":...,"reason":...}       финал
      {"ev":"error","msg":...}
  reason: silence | toggle | limit | mic

Руками:   ~/RASA/dictation/.venv/bin/python ~/RASA/dictation/dictated.py
Настройки: ~/RASA/dictation/config.json (перечитывается на каждом старте)
Сессии:    ~/RASA/dictation/sessions/
"""

from __future__ import annotations

import json
import queue
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path

import numpy as np

from playback_gate import PlaybackReference

HERE = Path(__file__).resolve().parent
CONFIG_PATH = HERE / "config.json"
SESSIONS = HERE / "sessions"
LOG_PATH = Path.home() / ".claude" / "logs" / "dictation.log"

SAMPLE_RATE = 16000
VAD_WINDOW = 512   # 32 мс — размер окна silero v5
VAD_CONTEXT = 64   # столько сэмплов прошлого окна модель требует на входе

DEFAULTS = {
    # Микрофон. null — каскад по приоритету ниже.
    # Можно прибить гвоздями: часть имени ("Universal Audio") или номер.
    "device": None,
    # Каскад: берём первое ПОДКЛЮЧЁННОЕ устройство сверху вниз. Если оно
    # отдаёт мёртвую тишину (ровные нули) — на ходу переходим к следующему,
    # запись при этом не прерывается.
    "device_priority": ["Universal Audio", "MacBook Pro", "iPhone"],
    # Ниже этого пика вход считается мёртвым (живой микрофон шумит ~0.001).
    "mic_dead_level": 0.0001,
    # Сколько слушать вход, прежде чем признать его мёртвым (сек).
    "mic_dead_after": 2.5,
    # Пауза, после которой кусок уходит на распознавание (сек).
    "seg_pause": 0.65,
    # Молчание, после которого диктовка выключается сама (сек).
    "stop_after": 18.0,
    # За сколько секунд до авто-стопа предупредить (HUD краснеет).
    "warn_before": 6.0,
    # Порог silero: выше — речь. 0.5 норма, 0.35 для тихой речи.
    "vad_threshold": 0.5,
    # Сколько звука прихватить ПЕРЕД первым словом (сек).
    "prefix_pad": 0.35,
    # Принудительно резать кусок, если говоришь без пауз дольше (сек).
    "max_segment": 12.0,
    # Предел одной диктовки (сек). 0 — без предела.
    "max_session": 3600.0,
    # Короткий сигнал на старте/стопе — слышно, когда смотришь не на экран.
    # Имена из /System/Library/Sounds (без .aiff). Послушать: dict sounds
    "sound": True,
    "sound_start": "Purr",     # включилось — мягкое «мурр», не тревожное
    "sound_stop": "Bottle",    # выключилось и текст есть
    "sound_empty": "Tink",     # выключилось, но речи не было
    "sound_volume": 0.4,
    # Промежуточное распознавание: текст видно ПОКА говоришь, не после паузы.
    "interim": True,
    "interim_min": 0.3,        # не чаще этого (сек)
    "interim_ratio": 0.1,      # и не чаще, чем 10% длины текущего куска
    "interim_max": 1.5,        # но хотя бы раз в столько секунд
    "interim_window": 8.0,     # черновик считаем по последним N сек фразы
    "asr_threads": 4,          # потоков ORT на распознавание
    "playback_gate": False,    # отсев звука из колонок (выключен)
    # Держать сырое аудио сессии (страховка: перераспознать при сбое).
    "keep_audio": True,
    # Удалять сессии старше N дней. 0 — не трогать.
    "keep_days": 14,
    # Выгружать модель после N сек простоя (0 — держать в памяти).
    # Держать ~1 ГБ вечно незачем: микрофон открывается раньше моделей,
    # поэтому холодный старт всё равно не теряет ни слова.
    "idle_unload": 900,
}


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    try:
        if CONFIG_PATH.exists():
            cfg.update(json.loads(CONFIG_PATH.read_text(encoding="utf-8")))
    except Exception as e:  # битый конфиг не роняет диктовку
        log(f"config битый, беру дефолты: {e}")
    return cfg


def log(msg: str) -> None:
    try:
        LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
        with LOG_PATH.open("a", encoding="utf-8") as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}\n")
    except Exception:
        pass


def emit(ev: str, **kw) -> None:
    try:
        sys.stdout.write(json.dumps({"ev": ev, **kw}, ensure_ascii=False) + "\n")
        sys.stdout.flush()
    except Exception:
        pass


def beep(name: str, volume: float = 0.4) -> None:
    if not name:
        return
    try:
        subprocess.Popen(
            ["/usr/bin/afplay", "-v", str(volume), f"/System/Library/Sounds/{name}.aiff"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        pass


def join_text(parts: list[str]) -> str:
    return " ".join(" ".join(p.strip() for p in parts if p and p.strip()).split())


class Vad:
    """silero-VAD v5 потоком: окно 512 сэмплов → вероятность речи."""

    def __init__(self, path: str):
        import onnxruntime as ort

        opts = ort.SessionOptions()
        opts.inter_op_num_threads = 1
        opts.intra_op_num_threads = 1
        self.sess = ort.InferenceSession(
            path, sess_options=opts, providers=["CPUExecutionProvider"]
        )
        self.sr = np.array(SAMPLE_RATE, dtype=np.int64)
        self.reset()

    def reset(self) -> None:
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        self.context = np.zeros(VAD_CONTEXT, dtype=np.float32)

    def __call__(self, chunk: np.ndarray) -> float:
        # v5 ждёт на входе контекст (64 сэмпла прошлого окна) + само окно;
        # без контекста модель молча отдаёт нули даже на громкой речи.
        x = np.concatenate([self.context, chunk]).astype(np.float32)
        self.context = chunk[-VAD_CONTEXT:].copy()
        out, self.state = self.sess.run(
            None, {"input": x.reshape(1, -1), "state": self.state, "sr": self.sr}
        )
        return float(out[0][0])


class Session:
    """Файлы сессии. Текст пишется сразу, аудио — параллельно."""

    def __init__(self, keep_audio: bool):
        SESSIONS.mkdir(parents=True, exist_ok=True)
        stamp = time.strftime("%Y-%m-%d_%H%M%S")
        self.txt_path = SESSIONS / f"{stamp}.txt"
        self.wav_path = SESSIONS / f"{stamp}.wav" if keep_audio else None
        self.txt = self.txt_path.open("a", encoding="utf-8")
        self.wav = None
        if self.wav_path:
            try:
                self.wav = wave.open(str(self.wav_path), "wb")
                self.wav.setnchannels(1)
                self.wav.setsampwidth(2)
                self.wav.setframerate(SAMPLE_RATE)
            except Exception as e:
                self.wav = None
                log(f"аудио-страховка не открылась: {e}")

    def write_text(self, chunk: str) -> None:
        """Кусок на диск немедленно — до всякой вставки в поле."""
        try:
            self.txt.write(chunk + "\n")
            self.txt.flush()
            import os

            os.fsync(self.txt.fileno())
        except Exception as e:
            log(f"текст не записался: {e}")

    def write_audio(self, samples: np.ndarray) -> None:
        if self.wav is None:
            return
        try:
            self.wav.writeframes((np.clip(samples, -1, 1) * 32767).astype(np.int16).tobytes())
        except Exception:
            pass

    def close(self) -> None:
        for h in (self.txt, self.wav):
            try:
                h and h.close()
            except Exception:
                pass


class Engine:
    def __init__(self):
        self.cfg = load_config()
        self.asr = None
        self.vad = None
        self.recording = False
        self.lock = threading.Lock()
        self.audio_q: queue.Queue = queue.Queue()
        self.asr_q: queue.Queue = queue.Queue()
        self.asr_done = threading.Event()
        self.asr_done.set()  # распознавать нечего; start() снимет, конец хвоста — поставит
        self.models_ready = threading.Event()
        self.models_lock = threading.Lock()  # грузит кто-то один: фоновая загрузка или старт
        self.interim_busy = False
        self.parts: list[str] = []
        self.stream = None
        self.session: Session | None = None
        self.stop_reason = "toggle"
        self.last_use = time.time()
        self.chain: list[tuple[int, str]] = []
        self.chain_pos = -1
        self.device_name = ""
        # Гейт «это звук из колонок, а не голос» — эксперимент, за всё время
        # ни одного срабатывания, а его поток читает выход непрерывно и держит
        # GIL. Включается только явно: "playback_gate": true в config.json.
        self.playback_reference = (
            PlaybackReference() if self.cfg.get("playback_gate") else None
        )

    # ---------- модели ----------

    def load_models(self) -> None:
        with self.models_lock:
            if self.asr is None:
                self._load_models()

    def _load_models(self) -> None:
        t0 = time.time()
        import onnx_asr
        from huggingface_hub import hf_hub_download

        # Пул потоков ORT задаём САМИ. По умолчанию onnxruntime берёт все
        # производительные ядра и держит их в spin-wait между вызовами RNNT —
        # замер 20.09.2026 на 25с аудио: дефолт 14.1с CPU / 2.13с стены,
        # с этими опциями 6.5с CPU / 1.98с стены. Вдвое дешевле и не медленнее;
        # именно этот жор грел машину и тормозил ввод во время диктовки.
        import onnxruntime as ort

        asr_opts = ort.SessionOptions()
        asr_opts.intra_op_num_threads = int(self.cfg.get("asr_threads") or 4)
        asr_opts.inter_op_num_threads = 1
        asr_opts.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        asr_opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
        asr_opts.add_session_config_entry("session.inter_op.allow_spinning", "0")
        asr = onnx_asr.load_model(
            "gigaam-v3-e2e-rnnt",
            sess_options=asr_opts,
            providers=["CPUExecutionProvider"],
        )
        # vad раньше asr: start() считает модели готовыми по asr
        self.vad = Vad(hf_hub_download("istupakov/silero-vad-onnx", "silero_vad.onnx"))
        self.asr = asr
        log(f"модели подняты за {time.time() - t0:.1f}с")

    # ---------- микрофон ----------

    def input_devices(self) -> list[tuple[int, str]]:
        import sounddevice as sd

        sd._terminate()  # перечитать список: карту могли воткнуть только что
        sd._initialize()
        return [
            (i, d["name"])
            for i, d in enumerate(sd.query_devices())
            if d["max_input_channels"] > 0
        ]

    def device_chain(self) -> list[tuple[int, str]]:
        """Очередь входов по закону: Universal Audio → MacBook → iPhone.

        Возвращает только подключённые. Первый — рабочий, остальные —
        запасные на случай, если вход окажется мёртвым (ровные нули).
        """
        devs = self.input_devices()
        want = self.cfg.get("device")

        if isinstance(want, int):
            return [(want, dict(devs).get(want, str(want)))]
        if want:  # прибито гвоздями в конфиге
            want_l = str(want).lower()
            hit = [(i, n) for i, n in devs if want_l in n.lower()]
            if hit:
                return hit
            log(f"устройство '{want}' не найдено — иду по каскаду")

        chain: list[tuple[int, str]] = []
        # Вход, выбранный в macOS (Настройки → Звук → Вход), — первым: подключил
        # AirPods и выбрал их — диктовка пишет с них. Мёртвый вход (нули) каскад
        # всё равно сменит на следующий.
        if self.cfg.get("prefer_system_input"):
            try:
                import sounddevice as sd

                di = sd.query_devices(kind="input")["index"]
                chain.extend((i, n) for i, n in devs if i == di)
            except Exception as e:
                log(f"системный вход не прочитан: {e}")
        for pattern in self.cfg.get("device_priority") or []:
            p = str(pattern).lower()
            for i, n in devs:
                if p in n.lower() and (i, n) not in chain:
                    chain.append((i, n))
        for d in devs:  # остальные входы — в самый конец, как последний шанс
            if d not in chain:
                chain.append(d)
        return chain

    # ---------- запись ----------

    def start(self) -> None:
        with self.lock:
            if self.recording:
                return
            self.last_use = time.time()  # idle_watch не выгрузит модели посреди старта
            self.cfg = load_config()  # правки конфига подхватываются на старте
            self.parts = []          # НОВАЯ сессия — старый текст не тащим
            self.stop_reason = "toggle"
            self.asr_done.clear()
            self.models_ready.clear()
            if self.asr is not None:
                self.models_ready.set()  # прогретый демон — стартуем мгновенно
            if self.vad is not None:
                self.vad.reset()
            while not self.audio_q.empty():
                self.audio_q.get_nowait()
            while not self.asr_q.empty():
                self.asr_q.get_nowait()

            try:
                self.session = Session(bool(self.cfg.get("keep_audio")))
            except Exception as e:
                self.session = None
                log(f"сессия не создалась: {e}")

            self.chain = self.device_chain()
            self.chain_pos = -1
            if not self._open_next_device():
                emit("error", msg="нет ни одного доступного входа")
                log("mic: цепочка пуста")
                return

            self.recording = True
            self.last_use = time.time()
            if self.playback_reference is not None:
                self.playback_reference.start()

        if self.cfg.get("sound"):
            beep(self.cfg.get("sound_start", "Purr"), float(self.cfg.get("sound_volume", 0.4)))
        emit(
            "start",
            file=str(self.session.txt_path) if self.session else "",
            device=self.device_name,
            warm=self.asr is not None,
        )
        # Модели грузим ПОСЛЕ открытия микрофона: звук уже копится в очереди,
        # поэтому на холодную не теряется ни одного слова.
        threading.Thread(target=self._ensure_models, daemon=True).start()
        threading.Thread(target=self._asr_loop, daemon=True).start()
        threading.Thread(target=self._vad_loop, daemon=True).start()

    def _ensure_models(self) -> None:
        try:
            self.load_models()
        except Exception as e:
            emit("error", msg=f"модель не поднялась: {e}")
            log(f"load_models failed: {e}")
            self.stop("model")
            return
        self.models_ready.set()

    def _open_next_device(self) -> bool:
        """Открыть следующий вход из каскада. False — цепочка кончилась."""
        import sounddevice as sd

        self._close_stream()
        while self.chain_pos + 1 < len(self.chain):
            self.chain_pos += 1
            idx, name = self.chain[self.chain_pos]
            try:
                self.stream = sd.InputStream(
                    samplerate=SAMPLE_RATE,
                    channels=1,
                    dtype="float32",
                    blocksize=VAD_WINDOW,
                    device=idx,
                    callback=self._on_audio,
                )
                self.stream.start()
                self.device_name = name
                log(f"вход: {name} (#{idx})")
                return True
            except Exception as e:
                self.stream = None
                log(f"вход {name} (#{idx}) не открылся: {e}")
        self.device_name = ""
        return False

    def _switch_device(self) -> bool:
        """Текущий вход отдаёт мёртвую тишину — уходим на следующий на ходу."""
        dead = self.device_name
        if not self._open_next_device():
            emit("error", msg=f"вход «{dead}» молчит, замены нет — проверь микрофон")
            log(f"mic dead: {dead}, замены нет")
            return False
        emit("mic_switch", **{"from": dead, "to": self.device_name})
        log(f"mic dead: {dead} → перешёл на {self.device_name}")
        return True

    def _on_audio(self, indata, frames, time_info, status) -> None:
        # аудио-callback: только в очередь, никакой обработки
        self.audio_q.put(indata[:, 0].copy())

    def stop(self, reason: str = "toggle") -> None:
        with self.lock:
            if not self.recording:
                return
            self.stop_reason = reason
            self.recording = False
            # стоп во время прогрева: микрофон закрыть сразу — сказанное ПОСЛЕ
            # стопа не должно попасть в текст; уже записанное доразберёт _vad_loop
            if not self.models_ready.is_set():
                self._close_stream()
        # хвост, ожидание ASR и событие stop доделает _vad_loop

    def _close_stream(self) -> None:
        if self.stream is not None:
            try:
                self.stream.stop()
                self.stream.close()
            except Exception:
                pass
            self.stream = None

    # ---------- разбор потока ----------

    def _vad_loop(self) -> None:
        """Обёртка: что бы ни упало внутри, Hammerspoon получит stop с текстом."""
        try:
            self._vad_loop_body()
        except Exception as e:
            log(f"vad loop упал: {e!r}")
            with self.lock:
                self.recording = False
            self._close_stream()
            self.asr_q.put(None)
            path = str(self.session.txt_path) if self.session else ""
            emit("error", msg=f"сбой записи: {e}")
            emit("stop", text=join_text(self.parts), reason="crash", file=path)

    def _vad_loop_body(self) -> None:
        cfg = self.cfg
        thr = float(cfg["vad_threshold"])
        seg_pause = float(cfg["seg_pause"])
        stop_after = float(cfg["stop_after"])
        warn_before = float(cfg["warn_before"])
        max_seg = float(cfg["max_segment"])
        max_session = float(cfg["max_session"])
        pad_len = int(float(cfg["prefix_pad"]) * SAMPLE_RATE)

        started = time.time()
        seg: list[np.ndarray] = []
        pre: list[np.ndarray] = []  # кольцо «до речи»
        pre_samples = 0
        in_speech = False
        last_voice = time.time()
        seg_started = None
        last_tick = 0.0
        was_silent = False
        peak = 0.0          # пик уровня между отсылками — полоска в HUD
        last_level = 0.0
        session_peak = 0.0  # сторож: вход вообще подаёт сигнал?
        mic_warned = False
        dead_level = float(cfg["mic_dead_level"])
        dead_after = float(cfg["mic_dead_after"])
        dev_started = time.time()
        interim_on = bool(cfg.get("interim", True))
        interim_min = float(cfg.get("interim_min", 0.3))
        interim_max = float(cfg.get("interim_max", 1.2))
        interim_ratio = float(cfg.get("interim_ratio", 0.1))
        last_interim = 0.0

        # Микрофон уже пишет, звук копится в очереди. Ждём модели и разгребаем
        # накопленное — речь, сказанная в первые секунды, не теряется.
        # Стоп во время прогрева или модели не поднялись — НЕ выходим молча:
        # иначе нет события stop, Hammerspoon навсегда думает, что идёт запись,
        # а сказанное за прогрев теряется. Доразбираем очередь и идём в финал.
        drain = False
        if not self.models_ready.is_set():
            emit("warming")
            if not self.models_ready.wait(timeout=90):
                with self.lock:
                    self.recording = False
                self.stop_reason = "model"
                with self.audio_q.mutex:
                    self.audio_q.queue.clear()
            elif self.vad is not None:
                self.vad.reset()
            started = last_voice = dev_started = time.time()
            if not self.recording:
                self._close_stream()      # новый звук не нужен, разбираем накопленное
                drain = True

        last_chunk = time.time()
        while self.recording or (drain and not self.audio_q.empty()):
            try:
                chunk = self.audio_q.get(timeout=0.2)
            except queue.Empty:
                # звук перестал идти (выдернули микрофон, ушли AirPods, закрыли крышку):
                # следующий вход по каскаду, а нет его — стоп с тем, что уже сказано
                if self.recording and time.time() - last_chunk >= 3.0:
                    log(f"mic: звук не идёт 3 с ({self.device_name})")
                    if self._switch_device():
                        last_chunk = dev_started = last_voice = time.time()
                        session_peak = 0.0
                        self.vad.reset()
                        seg, pre, pre_samples, in_speech = [], [], 0, False
                    else:
                        self.stop_reason = "nodevice"
                        with self.lock:
                            self.recording = False
                        break
                continue
            last_chunk = time.time()
            if len(chunk) != VAD_WINDOW:
                continue

            if self.session:
                self.session.write_audio(chunk)  # страховка: сырое аудио целиком

            p = float(np.abs(chunk).max())
            peak = max(peak, p)
            session_peak = max(session_peak, p)

            voiced = self.vad(chunk) >= thr
            now = time.time()

            if voiced:
                if not in_speech:
                    seg.extend(pre)  # 0.35с до первого слова, чтоб не срезать
                    pre = []
                    pre_samples = 0
                    in_speech = True
                    seg_started = now
                    if was_silent:
                        was_silent = False
                        emit("speech")
                seg.append(chunk)
                last_voice = now
            elif in_speech:
                seg.append(chunk)  # хвост фразы дописываем
                if now - last_voice >= seg_pause:
                    self._flush(seg)
                    seg, in_speech, seg_started = [], False, None
            else:
                pre.append(chunk)
                pre_samples += len(chunk)
                while pre_samples > pad_len and pre:
                    pre_samples -= len(pre.pop(0))

            # черновое распознавание на лету: видно, что говоришь, ещё до паузы
            if interim_on and in_speech and seg_started:
                every = min(interim_max, max(interim_min, (now - seg_started) * interim_ratio))
                if now - last_interim >= every:
                    last_interim = now
                    self._flush(seg, interim=True)

            # говорит без пауз слишком долго — режем, чтоб текст шёл на экран
            if in_speech and seg_started and now - seg_started >= max_seg:
                self._flush(seg)
                seg, in_speech, seg_started = [], False, None

            # живая полоска уровня — видно, что звук реально идёт
            if now - last_level >= 0.08:
                emit("level", peak=round(peak, 4), voice=in_speech, device=self.device_name)
                last_level, peak = now, 0.0

            # вход отдаёт ровные нули → на ходу переходим на следующий по каскаду
            if (
                not mic_warned
                and session_peak < dead_level
                and now - dev_started >= dead_after
            ):
                if self._switch_device():
                    dev_started, session_peak = time.time(), 0.0
                    self.vad.reset()
                    seg, pre, pre_samples, in_speech = [], [], 0, False
                    last_voice = time.time()
                else:
                    mic_warned = True

            idle = now - last_voice
            if not in_speech and idle >= 1.0 and now - last_tick >= 0.5:
                last_tick, was_silent = now, True
                emit(
                    "silence",
                    idle=round(idle, 1),
                    left=round(max(0.0, stop_after - idle), 1),
                    warn=bool(stop_after - idle <= warn_before),
                )

            if idle >= stop_after and not in_speech:
                self.stop_reason = "silence"
                with self.lock:
                    self.recording = False
                break

            if max_session and now - started >= max_session:
                self.stop_reason = "limit"
                with self.lock:
                    self.recording = False
                break

        # финал
        self._close_stream()
        if self.playback_reference is not None:
            self.playback_reference.stop()
        if seg:
            self._flush(seg)
        self.asr_q.put(None)
        self.asr_done.wait(timeout=60)  # дождаться хвоста распознавания
        text = join_text(self.parts)
        path = ""
        if self.session:
            path = str(self.session.txt_path)
            self.session.close()
            self.session = None
        if self.cfg.get("sound"):
            beep(
                self.cfg.get("sound_stop", "Bottle") if text else self.cfg.get("sound_empty", "Tink"),
                float(self.cfg.get("sound_volume", 0.4)),
            )
        emit("stop", text=text, reason=self.stop_reason, file=path)
        log(f"стоп ({self.stop_reason}), символов: {len(text)}, файл: {path}")
        self.last_use = time.time()
        self._rotate()

    def _flush(self, seg: list[np.ndarray], interim: bool = False) -> None:
        """interim=True — черновой прогон незакрытой фразы: только показать
        на экране, что речь идёт. В текст и на диск такое не попадает."""
        if not seg:
            return
        audio = np.concatenate(seg)
        if len(audio) < SAMPLE_RATE * 0.25:  # короче 0.25с — не речь
            return
        if not interim and self.playback_reference is not None:
            gate = self.playback_reference.score(audio)
            if gate["reject"]:
                emit("playback_reject", **gate)
                log(f"playback reject: {gate}")
                return
        if interim:
            if self.interim_busy:
                return  # предыдущий черновик ещё считается — не копим очередь
            if not self.asr_q.empty():
                return  # в очереди чистовой кусок — он важнее черновика
            # черновик считаем по ХВОСТУ фразы: на длинной речи полный прогон
            # растёт до потолка сегмента и один занимает ASR-поток целиком,
            # из-за чего готовый текст приезжал в окно с опозданием до минуты
            win = float(self.cfg.get("interim_window") or 0)
            if win > 0:
                need = int(SAMPLE_RATE * win)
                if len(audio) > need:
                    audio = audio[-need:]
            self.interim_busy = True
        self.asr_q.put((audio, interim))

    def _asr_loop(self) -> None:
        while True:
            item = self.asr_q.get()
            if item is None:
                break
            audio, interim = item
            try:
                text = (self.asr.recognize(audio, sample_rate=SAMPLE_RATE) or "").strip()
            except Exception as e:
                if interim:
                    self.interim_busy = False
                    continue
                emit("error", msg=f"распознавание упало: {e}")
                log(f"asr failed: {e}")
                continue
            if interim:
                self.interim_busy = False
                if text:
                    emit("interim", text=join_text(self.parts + [text]), tail=text)
                continue
            if not text:
                continue
            self.parts.append(text)
            if self.session:
                self.session.write_text(text)  # на диск ДО отдачи наружу
            emit("partial", text=join_text(self.parts), tail=text)
        self.asr_done.set()

    # ---------- сервис ----------

    def status(self) -> None:
        emit(
            "status",
            recording=self.recording,
            loaded=self.asr is not None,
            chars=len(join_text(self.parts)),
        )

    def _rotate(self) -> None:
        days = int(self.cfg.get("keep_days") or 0)
        if not days or not SESSIONS.exists():
            return
        edge = time.time() - days * 86400
        for f in SESSIONS.iterdir():
            try:
                # чистим только аудио: текст лёгкий, история диктовок остаётся вся
                if f.is_file() and f.suffix == ".wav" and f.stat().st_mtime < edge:
                    f.unlink()
            except Exception:
                pass

    def idle_watch(self) -> None:
        while True:
            time.sleep(60)
            n = int(self.cfg.get("idle_unload") or 0)
            with self.lock:  # под замком: start() не увидит полувыгруженные модели
                # asr_done: хвост длинной диктовки ещё распознаётся — модели не трогать
                if (n and not self.recording and self.asr_done.is_set() and self.asr is not None
                        and time.time() - self.last_use > n):
                    self.asr = self.vad = None
                    log("модели выгружены (простой)")


def main() -> None:
    if "--list-devices" in sys.argv:
        import sounddevice as sd

        print(sd.query_devices())
        return

    eng = Engine()

    # Самопроверка установщика: модели обязаны подняться, иначе код не 0
    if "--selftest" in sys.argv:
        eng.load_models()
        assert eng.asr is not None and eng.vad is not None
        emit("ready")
        return

    # Модели грузим в фоне: команды читаем сразу. Иначе тап в первые секунды
    # после входа или пробуждения ждал загрузки — фраза терялась, а второй тап
    # уходил в пустоту. Старт во время загрузки идёт путём «прогрева».
    def preload() -> None:
        try:
            eng.load_models()
        except Exception as e:
            log(f"preload failed: {e}")

    threading.Thread(target=preload, daemon=True).start()
    threading.Thread(target=eng.idle_watch, daemon=True).start()
    emit("ready")
    log("демон поднят")

    for line in sys.stdin:
        cmd = line.strip().lower()
        if cmd == "start":
            eng.start()
        elif cmd == "stop":
            eng.stop("toggle")
        elif cmd == "toggle":
            eng.stop("toggle") if eng.recording else eng.start()
        elif cmd == "status":
            eng.status()
        elif cmd in ("quit", "exit"):
            eng.stop("toggle")
            time.sleep(0.5)
            break
    log("демон завершён")


if __name__ == "__main__":
    main()

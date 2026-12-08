#!/usr/bin/env python3
"""
TNN_MAC - VSD Squadron FPGA Mini host GUI
Draw a 28x28 MNIST-style digit, load all layer parameters, transfer activations,
trigger full L1->L2->L3->Argmax inference via UART CMD 0x05, and receive the
FPGA's classification result (CMD 0x84: predicted digit 0-9 + 10 INT16 scores +
hardware status flags), with a live mid-right Neural Network Working
Visualization featuring Input and Output panes.

Protocol:
  Host -> FPGA: A5, CMD, LEN_LO, LEN_HI, PAYLOAD, CRC_LO, CRC_HI
  CRC-16/CCITT-FALSE covers CMD + LEN_LO + LEN_HI + PAYLOAD (not sync).
  CMD 02 = load packed weights (L1 @ 0, L2 @ 6272, L3 @ 7296)
  CMD 03 = load biases (0..255 L1, 256..383 L2, 384..393 L3)
  CMD 05 = start full L1->L2->L3->Argmax inference
  CMD 06 = load 784 UINT8 input activations
  FPGA -> Host: CMD 84, payload length 23:
    byte 0      : predicted digit (0..9)
    bytes 1..20 : 10 INT16 class scores (little-endian)
    byte 21     : hardware status flags bitmask
    byte 22     : reserved (0x00)
"""

import os
import queue
import threading
import time
import tkinter as tk
from tkinter import ttk, filedialog, messagebox

try:
    import serial
    from serial.tools import list_ports
except ImportError:
    raise SystemExit("Missing pyserial. Install with: python -m pip install pyserial")

try:
    from PIL import Image, ImageDraw, ImageFilter, ImageTk
except ImportError:
    raise SystemExit("Missing Pillow. Install with: python -m pip install pillow")

try:
    import numpy as np
except ImportError:
    np = None


BAUD_RATE = 115200
SYNC = 0xA5
CMD_LOAD_WEIGHTS = 0x02
CMD_LOAD_BIASES = 0x03
CMD_START_INFERENCE = 0x05
CMD_LOAD_ACTIVATIONS = 0x06
CMD_RESULT_FINAL = 0x84

INPUT_W = 28
INPUT_H = 28
ACTIVATION_COUNT = 784
CANVAS_SIZE = 196       # 7 x 28
PREVIEW_SIZE = 84       # 3 x 28
VIZ_INPUT_SIZE = 84     # 3 x 28

# Per-layer weights per bank (16-bit words) and SPRAM base offsets
L1_WEIGHTS_PER_BANK = 6272   # 98 words/neuron x 64 neurons/bank
L2_WEIGHTS_PER_BANK = 1024   # 32 words/neuron x 32 neurons/bank
L3_WEIGHTS_PER_BANK = 160    # 16 words/neuron x 10 neurons (bank 0 only)
L2_BASE_ADDR = 6272
L3_BASE_ADDR = 7296

BIAS_COUNT = 394             # L1(256) + L2(128) + L3(10)
L1_Q31_MULT = 25947218
L2_Q31_MULT = 223607021
RESULT_PACKET_LEN_L2 = 7
RESULT_PACKET_LEN_FINAL = 23
INFERENCE_TIMEOUT_MS = 30000


def crc16_ccitt_false(data: bytes) -> int:
    crc = 0xFFFF
    for value in data:
        crc ^= value << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def make_packet(command: int, payload: bytes) -> bytes:
    length = len(payload)
    header_and_payload = bytes((command, length & 0xFF, (length >> 8) & 0xFF)) + payload
    crc = crc16_ccitt_false(header_and_payload)
    return bytes((SYNC,)) + header_and_payload + bytes((crc & 0xFF, crc >> 8))


def read_hex_words(path: str, expected_count: int, bits: int, label: str):
    values = []
    with open(path, "r", encoding="utf-8") as f:
        for line_number, raw in enumerate(f, 1):
            line = raw.split("#", 1)[0].split("//", 1)[0].strip()
            if not line:
                continue
            token = line.split()[0]
            if token.lower().startswith("0x"):
                token = token[2:]
            try:
                value = int(token, 16)
            except ValueError as exc:
                raise ValueError(f"{label}: invalid hex at line {line_number}: {token}") from exc
            if value < 0 or value >= (1 << bits):
                raise ValueError(f"{label}: value at line {line_number} does not fit {bits} bits")
            values.append(value)
    if len(values) != expected_count:
        raise ValueError(
            f"{label}: expected {expected_count} words, found {len(values)} in {os.path.basename(path)}"
        )
    return values


def load_model_hex_files(folder: str):
    """Read L1/L2/L3 bank hex files and INT32 biases from an export folder."""
    banks = [
        read_hex_words(os.path.join(folder, f"layer1_bank{b}.hex"), L1_WEIGHTS_PER_BANK, 16, f"L1 Bank {b}")
        for b in range(4)
    ]
    l2_banks = [
        read_hex_words(os.path.join(folder, f"layer2_bank{b}.hex"), L2_WEIGHTS_PER_BANK, 16, f"L2 Bank {b}")
        for b in range(4)
    ]
    l3_banks = [
        read_hex_words(os.path.join(folder, "layer3_bank0.hex"), L3_WEIGHTS_PER_BANK, 16, "L3 Bank 0")
    ]
    biases_l1 = read_hex_words(os.path.join(folder, "layer1_all_biases.hex"), 256, 32, "L1 Biases")
    biases_l2 = read_hex_words(os.path.join(folder, "layer2_biases.hex"), 128, 32, "L2 Biases")
    biases_l3 = read_hex_words(os.path.join(folder, "layer3_biases.hex"), 10, 32, "L3 Biases")
    return banks, l2_banks, l3_banks, biases_l1 + biases_l2 + biases_l3


def make_mnist_image(drawing: Image.Image) -> Image.Image:
    """Fit ink inside 20x20 with soft anti-aliased edges and MNIST center-of-mass centering."""
    bbox = drawing.getbbox()
    result = Image.new("L", (INPUT_W, INPUT_H), 0)
    if not bbox:
        return result
    cropped = drawing.crop(bbox).filter(ImageFilter.GaussianBlur(radius=1.2))
    cropped.thumbnail((20, 20), Image.Resampling.LANCZOS)
    base_x = (INPUT_W - cropped.width) // 2
    base_y = (INPUT_H - cropped.height) // 2
    tmp = Image.new("L", (INPUT_W, INPUT_H), 0)
    tmp.paste(cropped, (base_x, base_y))

    px = list(tmp.tobytes())
    total = sum(px)
    if total > 0:
        cx = sum((i % INPUT_W) * v for i, v in enumerate(px)) / total
        cy = sum((i // INPUT_W) * v for i, v in enumerate(px)) / total
        dx = max(-4, min(4, int(round(13.5 - cx))))
        dy = max(-4, min(4, int(round(13.5 - cy))))
        x = max(0, min(INPUT_W - cropped.width, base_x + dx))
        y = max(0, min(INPUT_H - cropped.height, base_y + dy))
    else:
        x, y = base_x, base_y
    result.paste(cropped, (x, y))
    return result


def _blend_hex(c_low: str, c_high: str, t: float) -> str:
    """Linearly interpolate two #RRGGBB colors for t in [0, 1]."""
    t = max(0.0, min(1.0, float(t)))
    r0, g0, b0 = int(c_low[1:3], 16), int(c_low[3:5], 16), int(c_low[5:7], 16)
    r1, g1, b1 = int(c_high[1:3], 16), int(c_high[3:5], 16), int(c_high[5:7], 16)
    r = int(round(r0 + (r1 - r0) * t))
    g = int(round(g0 + (g1 - g0) * t))
    b = int(round(b0 + (b1 - b0) * t))
    return f"#{r:02X}{g:02X}{b:02X}"


class HardwareMirrorModel:
    """Bit-exact fixed-point mirror of FPGA L1->L2->L3 for live layer visualization."""

    def __init__(self):
        self.loaded = False
        self.w1 = None
        self.w2 = None
        self.w3 = None
        self.b1 = None
        self.b2 = None
        self.b3 = None
        # Coarsened bucket mean edge signs between visual node groups
        self.edges_in_l1 = None
        self.edges_l1_l2 = None
        self.edges_l2_l3 = None

    @staticmethod
    def _unpack_layer(bank_words, num_neurons, words_per_neuron, neurons_per_bank):
        fan_in = words_per_neuron * 8
        if np is not None:
            mat = np.zeros((num_neurons, fan_in), dtype=np.int16)
            for b, words in enumerate(bank_words):
                base_n = b * neurons_per_bank
                arr = np.asarray(words, dtype=np.uint16)
                for ln in range(neurons_per_bank):
                    n_idx = base_n + ln
                    if n_idx >= num_neurons:
                        break
                    chunk = arr[ln * words_per_neuron : (ln + 1) * words_per_neuron]
                    for off in range(8):
                        codes = (chunk >> (2 * off)) & 0b11
                        row_slice = mat[n_idx, off::8]
                        row_slice[codes == 1] = 1
                        row_slice[codes == 2] = -1
            return mat

        mat = [[0] * fan_in for _ in range(num_neurons)]
        for b, words in enumerate(bank_words):
            base_n = b * neurons_per_bank
            for ln in range(neurons_per_bank):
                n_idx = base_n + ln
                if n_idx >= num_neurons:
                    break
                row = mat[n_idx]
                base_w = ln * words_per_neuron
                for wi in range(words_per_neuron):
                    word = words[base_w + wi]
                    for off in range(8):
                        code = (word >> (2 * off)) & 0b11
                        if code == 1:
                            row[wi * 8 + off] = 1
                        elif code == 2:
                            row[wi * 8 + off] = -1
        return mat

    @staticmethod
    def _signed32(vals):
        signed = [v - 0x100000000 if v >= 0x80000000 else v for v in vals]
        return np.asarray(signed, dtype=np.int64) if np is not None else signed

    @staticmethod
    def _bucket_weights(mat, out_groups, in_groups):
        """Average ternary weight matrix into (out_groups, in_groups) for visual edges."""
        if np is not None:
            rows = np.array_split(mat.astype(np.float32), out_groups, axis=0)
            out = np.zeros((out_groups, in_groups), dtype=np.float32)
            for oi, r in enumerate(rows):
                cols = np.array_split(r, in_groups, axis=1)
                for ii, c in enumerate(cols):
                    out[oi, ii] = float(c.mean())
            return out.tolist()

        num_out = len(mat)
        num_in = len(mat[0])
        out = []
        for oi in range(out_groups):
            r0 = (oi * num_out) // out_groups
            r1 = ((oi + 1) * num_out) // out_groups
            row_vals = []
            for ii in range(in_groups):
                c0 = (ii * num_in) // in_groups
                c1 = ((ii + 1) * num_in) // in_groups
                total = 0
                cnt = 0
                for rr in range(r0, r1):
                    row = mat[rr]
                    for cc in range(c0, c1):
                        total += row[cc]
                        cnt += 1
                row_vals.append(total / max(1, cnt))
            out.append(row_vals)
        return out

    def load_from_raw(self, banks, l2_banks, l3_banks, biases):
        self.w1 = self._unpack_layer(banks, 256, 98, 64)
        self.w2 = self._unpack_layer(l2_banks, 128, 32, 32)
        self.w3 = self._unpack_layer(l3_banks, 10, 16, 10)
        self.b1 = self._signed32(biases[:256])
        self.b2 = self._signed32(biases[256:384])
        self.b3 = self._signed32(biases[384:394])
        self.edges_in_l1 = self._bucket_weights(self.w1, 10, 10)
        self.edges_l1_l2 = self._bucket_weights(self.w2, 8, 10)
        self.edges_l2_l3 = self._bucket_weights(self.w3, 10, 8)
        self.loaded = True

    def forward_activations(self, pixels):
        """Return (a1_256, a2_128, y3_10) using exact FPGA Q31 requantization."""
        if not self.loaded:
            return None, None, None

        if np is not None:
            x = np.asarray(pixels, dtype=np.int64)
            acc1 = self.w1.astype(np.int64) @ x + self.b1
            a1 = np.zeros(256, dtype=np.int64)
            pos1 = acc1 > 0
            a1[pos1] = np.clip((acc1[pos1] * L1_Q31_MULT + (1 << 30)) >> 31, 0, 255)

            acc2 = self.w2.astype(np.int64) @ a1 + self.b2
            a2 = np.zeros(128, dtype=np.int64)
            pos2 = acc2 > 0
            a2[pos2] = np.clip((acc2[pos2] * L2_Q31_MULT + (1 << 30)) >> 31, 0, 255)

            y3 = self.w3.astype(np.int64) @ a2 + self.b3
            return a1.tolist(), a2.tolist(), y3.tolist()

        def q31_vec(w, x, b, mult):
            res = []
            for row, bias in zip(w, b):
                acc = bias + sum(wi * xi for wi, xi in zip(row, x))
                if acc <= 0:
                    res.append(0)
                else:
                    q = (acc * mult + (1 << 30)) >> 31
                    res.append(255 if q > 255 else q)
            return res

        a1 = q31_vec(self.w1, pixels, self.b1, L1_Q31_MULT)
        a2 = q31_vec(self.w2, a1, self.b2, L2_Q31_MULT)
        y3 = [bias + sum(wi * xi for wi, xi in zip(row, a2)) for row, bias in zip(self.w3, self.b3)]
        return a1, a2, y3


class ResultPacketParser:
    def __init__(self):
        self.buffer = bytearray()

    def feed(self, data: bytes):
        self.buffer.extend(data)
        packets = []
        while True:
            try:
                sync_at = self.buffer.index(SYNC)
            except ValueError:
                self.buffer.clear()
                break
            if sync_at:
                del self.buffer[:sync_at]
            if len(self.buffer) < 6:
                break
            command = self.buffer[1]
            length = self.buffer[2] | (self.buffer[3] << 8)
            if length > 256:
                del self.buffer[0]
                continue
            total_len = 1 + 1 + 2 + length + 2
            if len(self.buffer) < total_len:
                break
            candidate = bytes(self.buffer[:total_len])
            received_crc = candidate[-2] | (candidate[-1] << 8)
            calculated_crc = crc16_ccitt_false(candidate[1:-2])
            if received_crc != calculated_crc:
                del self.buffer[0]
                continue
            del self.buffer[:total_len]

            if command == CMD_RESULT_FINAL and length == RESULT_PACKET_LEN_FINAL:
                payload = candidate[4:-2]
                predicted_digit = payload[0] & 0x0F
                class_scores = [
                    int.from_bytes(payload[1 + i * 2 : 3 + i * 2], "little", signed=True)
                    for i in range(10)
                ]
                hw_status_flags = payload[21]
                packets.append(("final", predicted_digit, class_scores, hw_status_flags))
            elif command == 0x83 and length == RESULT_PACKET_LEN_L2:
                payload = candidate[4:-2]
                group = payload[0]
                acc = int.from_bytes(payload[1:3], "little", signed=True)
                out = payload[3]
                packets.append(("l2", group, acc, out))
        return packets


class NeuralNetworkVisualizer:
    """Mid-right live TNN working visualization with dedicated Input and Output panes."""

    STAGE_NAMES = ("IN 784", "L1 256", "L2 128", "L3 10", "Argmax")

    def __init__(self, parent, mirror_model: HardwareMirrorModel):
        self.mirror = mirror_model
        self.frame = ttk.LabelFrame(
            parent,
            text="6. Neural Network Working Visualization (784 → 256 → 128 → 10 TNN)",
            padding=6,
        )

        self.stage_var = tk.StringVar(value="Idle — draw a digit and load model/activations.")
        self.in_stats_var = tk.StringVar(value="Active: 0/784\nPeak: 0")
        self.out_source_var = tk.StringVar(value="Waiting FPGA")
        self.out_summary_var = tk.StringVar(value="Pred: —\nRTT: —")
        self.hover_var = tk.StringVar(
            value="Edges: Green +1 / Amber -1 | Node glow: Activation | Hover node for details"
        )

        self.input_pixels = [0] * ACTIVATION_COUNT
        self.l1_acts = [0] * 256
        self.l2_acts = [0] * 128
        self.fpga_scores = None
        self.fpga_digit = None
        self.fpga_rtt_ms = None

        self.active_stage = -1
        self.anim_step = -1
        self.anim_token = 0
        self.pending_fpga = None
        self.in_photo = None
        self.node_records = {}

        self._build_ui()
        self.render_network()
        self.render_output_bars()

    def _build_ui(self):
        # Top pipeline strip
        top_bar = ttk.Frame(self.frame)
        top_bar.pack(fill="x", pady=(0, 5))

        pills_row = ttk.Frame(top_bar)
        pills_row.pack(fill="x")
        self.stage_pills = []
        for idx, title in enumerate(self.STAGE_NAMES):
            if idx > 0:
                ttk.Label(pills_row, text="→", foreground="#64748B").pack(side="left", padx=1)
            lbl = tk.Label(
                pills_row,
                text=title,
                font=("Segoe UI", 8, "bold"),
                bg="#E2E8F0",
                fg="#334155",
                padx=5,
                pady=2,
                relief="flat",
            )
            lbl.pack(side="left")
            self.stage_pills.append(lbl)

        ttk.Label(
            top_bar,
            textvariable=self.stage_var,
            font=("Segoe UI", 8),
            foreground="#1E40AF",
            wraplength=370,
        ).pack(anchor="w", pady=(3, 0))

        # Middle 3-pane body: Input Pane | Live Network Graph | Output Pane
        triad = ttk.Frame(self.frame)
        triad.pack(fill="both", expand=True)
        triad.columnconfigure(0, weight=0)
        triad.columnconfigure(1, weight=1)
        triad.columnconfigure(2, weight=0)
        triad.rowconfigure(0, weight=1)

        # Input Pane
        in_box = ttk.LabelFrame(triad, text="Input Pane", padding=4)
        in_box.grid(row=0, column=0, sticky="ns", padx=(0, 5))

        in_slot = tk.Frame(
            in_box,
            width=VIZ_INPUT_SIZE + 2,
            height=VIZ_INPUT_SIZE + 2,
            bg="#0F172A",
            highlightthickness=1,
            highlightbackground="#475569",
        )
        in_slot.pack()
        in_slot.pack_propagate(False)
        self.in_image_label = tk.Label(in_slot, bg="#0F172A", fg="#94A3B8", text="28×28\nIN", font=("Consolas", 8))
        self.in_image_label.pack(fill="both", expand=True)

        ttk.Label(
            in_box, textvariable=self.in_stats_var, font=("Consolas", 8), justify="center"
        ).pack(pady=(4, 4))

        ttk.Label(in_box, text="Row Profile", font=("Segoe UI", 7), foreground="#475569").pack()
        self.in_profile_canvas = tk.Canvas(
            in_box, width=84, height=130, bg="#0F172A", highlightthickness=1, highlightbackground="#334155"
        )
        self.in_profile_canvas.pack(pady=(2, 0))

        # Center Network Graph Canvas
        graph_box = ttk.LabelFrame(triad, text="Live TNN Layers", padding=4)
        graph_box.grid(row=0, column=1, sticky="nsew", padx=(0, 5))

        self.net_canvas = tk.Canvas(
            graph_box,
            width=196,
            height=305,
            bg="#0F172A",
            highlightthickness=1,
            highlightbackground="#334155",
        )
        self.net_canvas.pack(fill="both", expand=True)
        self.net_canvas.bind("<Configure>", lambda _e: self.render_network())
        self.net_canvas.bind("<Motion>", self._on_hover)
        self.net_canvas.bind("<Leave>", lambda _e: self._reset_hover_text())

        # Output Pane
        out_box = ttk.LabelFrame(triad, text="Output Pane", padding=4)
        out_box.grid(row=0, column=2, sticky="ns")

        self.out_source_lbl = tk.Label(
            out_box,
            textvariable=self.out_source_var,
            font=("Segoe UI", 8, "bold"),
            bg="#E2E8F0",
            fg="#334155",
            padx=4,
            pady=1,
        )
        self.out_source_lbl.pack(fill="x", pady=(0, 4))

        self.out_canvas = tk.Canvas(
            out_box,
            width=116,
            height=230,
            bg="#0F172A",
            highlightthickness=1,
            highlightbackground="#334155",
        )
        self.out_canvas.pack()

        ttk.Label(
            out_box,
            textvariable=self.out_summary_var,
            font=("Consolas", 8, "bold"),
            justify="center",
        ).pack(pady=(4, 0))

        # Bottom hover/legend strip
        ttk.Label(
            self.frame,
            textvariable=self.hover_var,
            font=("Consolas", 8),
            foreground="#334155",
            wraplength=380,
        ).pack(anchor="w", pady=(4, 0))

    def _set_stage_pills(self, stage_idx: int, mode: str = "active"):
        self.active_stage = stage_idx
        for idx, lbl in enumerate(self.stage_pills):
            if mode == "error" and idx == stage_idx:
                lbl.configure(bg="#DC2626", fg="#FFFFFF")
            elif mode == "done":
                lbl.configure(bg="#16A34A", fg="#FFFFFF")
            elif idx < stage_idx:
                lbl.configure(bg="#0284C7", fg="#FFFFFF")
            elif idx == stage_idx:
                lbl.configure(bg="#F59E0B", fg="#111827")
            else:
                lbl.configure(bg="#E2E8F0", fg="#334155")

    def _reset_hover_text(self):
        self.hover_var.set("Edges: Green +1 / Amber -1 | Node glow: Activation | Hover node for details")

    def _on_hover(self, event):
        items = self.net_canvas.find_overlapping(event.x - 4, event.y - 4, event.x + 4, event.y + 4)
        for item in reversed(items):
            if item in self.node_records:
                self.hover_var.set(self.node_records[item])
                return
        self._reset_hover_text()

    def set_input_image(self, prepared_img: Image.Image, stage_note: str = None):
        pixels = list(prepared_img.tobytes())
        self.input_pixels = pixels
        active_px = sum(1 for p in pixels if p > 0)
        peak_px = max(pixels) if pixels else 0
        self.in_stats_var.set(f"Active: {active_px}/784\nPeak: {peak_px}")

        # Colorized heat thumbnail for Input Pane
        heat_rgb = []
        for p in pixels:
            if p == 0:
                heat_rgb.append((15, 23, 42))
            else:
                t = p / 255.0
                heat_rgb.append((int(30 + 180 * t), int(120 + 135 * t), int(200 + 55 * t)))
        heat_img = Image.new("RGB", (INPUT_W, INPUT_H))
        heat_img.putdata(heat_rgb)
        enlarged = heat_img.resize((VIZ_INPUT_SIZE, VIZ_INPUT_SIZE), Image.Resampling.NEAREST)
        self.in_photo = ImageTk.PhotoImage(enlarged)
        self.in_image_label.configure(image=self.in_photo, text="")

        # Draw 14 paired row-energy bars inside Input Pane
        self.in_profile_canvas.delete("all")
        row_avgs = []
        for r in range(0, INPUT_H, 2):
            band = pixels[r * INPUT_W : (r + 2) * INPUT_W]
            row_avgs.append(sum(band) / (2 * INPUT_W * 255.0))
        bar_h = 122 / len(row_avgs)
        for idx, val in enumerate(row_avgs):
            y0 = 4 + idx * bar_h
            y1 = y0 + max(3, bar_h - 2)
            bw = int(round(val * 74))
            color = _blend_hex("#1E293B", "#38BDF8", val)
            self.in_profile_canvas.create_rectangle(5, y0, 5 + bw, y1, fill=color, outline="")

        if self.mirror.loaded:
            a1, a2, _ = self.mirror.forward_activations(pixels)
            if a1 is not None:
                self.l1_acts = a1
                self.l2_acts = a2

        if stage_note:
            self.stage_var.set(stage_note)
        self.render_network()

    def clear_visual(self):
        self.anim_token += 1
        self.anim_step = -1
        self.pending_fpga = None
        self.fpga_scores = None
        self.fpga_digit = None
        self.fpga_rtt_ms = None
        self.l1_acts = [0] * 256
        self.l2_acts = [0] * 128
        self.in_photo = None
        self.in_image_label.configure(image="", text="28×28\nIN")
        self.in_profile_canvas.delete("all")
        self.input_pixels = [0] * ACTIVATION_COUNT
        self.in_stats_var.set("Active: 0/784\nPeak: 0")
        self.out_source_var.set("Waiting FPGA")
        self.out_source_lbl.configure(bg="#E2E8F0", fg="#334155")
        self.out_summary_var.set("Pred: —\nRTT: —")
        self._set_stage_pills(-1)
        self.stage_var.set("Idle — draw a digit and upload activations.")
        self.render_network()
        self.render_output_bars()

    def on_model_progress(self, text: str):
        self._set_stage_pills(1, mode="active")
        self.stage_var.set(text)

    def on_model_loaded(self):
        if self.input_pixels and any(self.input_pixels):
            a1, a2, _ = self.mirror.forward_activations(self.input_pixels)
            if a1 is not None:
                self.l1_acts = a1
                self.l2_acts = a2
        self._set_stage_pills(0)
        self.stage_var.set("Model loaded (29,344 ternary weights, 394 biases). Ready.")
        self.render_network()

    def on_activations_uploaded(self):
        self._set_stage_pills(0, mode="active")
        self.fpga_scores = None
        self.fpga_digit = None
        self.fpga_rtt_ms = None
        self.out_source_var.set("Armed / Ready")
        self.out_source_lbl.configure(bg="#DBEAFE", fg="#1E40AF")
        self.out_summary_var.set("Pred: ?\nRTT: —")
        self.stage_var.set("784 UINT8 pixels stored in FPGA Buffer A. Arm & Run START.")
        self.render_network()
        self.render_output_bars()

    def start_inference_wave(self, root_widget):
        self.anim_token += 1
        token = self.anim_token
        self.pending_fpga = None
        self.fpga_scores = None
        self.fpga_digit = None
        self.fpga_rtt_ms = None
        self.out_source_var.set("Running FPGA...")
        self.out_source_lbl.configure(bg="#FEF3C7", fg="#92400E")
        self.out_summary_var.set("Pred: ...\nRTT: —")

        if self.mirror.loaded and self.input_pixels:
            a1, a2, _ = self.mirror.forward_activations(self.input_pixels)
            if a1 is not None:
                self.l1_acts = a1
                self.l2_acts = a2

        def _tick(step):
            if token != self.anim_token:
                return
            self.anim_step = step
            self._set_stage_pills(min(step, 4), mode="active")
            labels = (
                "Layer 0: Streaming 784 input activations...",
                "Layer 1: Computing 256 neurons (784 MACs + Q31)...",
                "Layer 2: Computing 128 neurons (256 MACs + Q31)...",
                "Layer 3: Computing 10 INT16 class scores...",
                "Argmax: Selecting winning digit & sending CMD 0x84...",
            )
            self.stage_var.set(labels[min(step, 4)])
            self.render_network()
            if step < 4:
                root_widget.after(75, lambda s=step + 1: _tick(s))
            elif self.pending_fpga is not None:
                digit, scores, rtt_ms = self.pending_fpga
                self.pending_fpga = None
                self._commit_fpga_result(digit, scores, rtt_ms)

        _tick(0)

    def on_fpga_result(self, predicted_digit: int, class_scores, rtt_ms: float):
        if 0 <= self.anim_step < 4:
            self.pending_fpga = (predicted_digit, list(class_scores), rtt_ms)
            return
        self._commit_fpga_result(predicted_digit, list(class_scores), rtt_ms)

    def _commit_fpga_result(self, predicted_digit: int, class_scores, rtt_ms: float):
        self.anim_step = 4
        self.fpga_digit = predicted_digit
        self.fpga_scores = class_scores
        self.fpga_rtt_ms = rtt_ms
        self._set_stage_pills(4, mode="done")
        self.out_source_var.set("FPGA CMD 0x84")
        self.out_source_lbl.configure(bg="#DCFCE7", fg="#166534")
        self.out_summary_var.set(f"Argmax: {predicted_digit}\nRTT: {rtt_ms:.1f} ms")
        self.stage_var.set(
            f"Complete — FPGA predicted {predicted_digit} (Argmax INT16={class_scores[predicted_digit]}) in {rtt_ms:.1f} ms."
        )
        self.render_network()
        self.render_output_bars()

    def on_timeout(self):
        self.anim_token += 1
        self.pending_fpga = None
        self._set_stage_pills(max(0, self.anim_step), mode="error")
        self.out_source_var.set("Timed Out")
        self.out_source_lbl.configure(bg="#FEE2E2", fg="#991B1B")
        self.stage_var.set("Timed out waiting for FPGA CMD 0x84 response.")
        self.render_network()
        self.render_output_bars()

    @staticmethod
    def _bucket_means(values, num_groups):
        if not values:
            return [0.0] * num_groups
        n = len(values)
        out = []
        for g in range(num_groups):
            i0 = (g * n) // num_groups
            i1 = ((g + 1) * n) // num_groups
            chunk = values[i0:i1]
            # Use weighted blend of mean and max so sparse high activations remain clearly visible
            mean_v = sum(chunk) / max(1, len(chunk))
            peak_v = max(chunk)
            out.append(0.45 * mean_v + 0.55 * peak_v)
        return out

    def render_network(self):
        c = self.net_canvas
        c.delete("all")
        self.node_records.clear()

        w = max(210, c.winfo_width())
        h = max(280, c.winfo_height())

        xs = [int(w * 0.14), int(w * 0.39), int(w * 0.64), int(w * 0.87)]
        top_y = 32
        bot_y = h - 18

        in_vals = [v / 255.0 for v in self._bucket_means(self.input_pixels, 10)]
        l1_vals = [v / 255.0 for v in self._bucket_means(self.l1_acts, 10)]
        l2_vals = [v / 255.0 for v in self._bucket_means(self.l2_acts, 8)]

        if self.fpga_scores is not None:
            s_min = min(self.fpga_scores)
            s_max = max(self.fpga_scores)
            span = max(1, s_max - s_min)
            out_vals = [(s - s_min) / span for s in self.fpga_scores]
        else:
            out_vals = [0.0] * 10

        def _node_ys(count):
            if count <= 1:
                return [(top_y + bot_y) / 2.0]
            step = (bot_y - top_y) / (count - 1)
            return [top_y + i * step for i in range(count)]

        coords = [
            [(xs[0], y) for y in _node_ys(10)],
            [(xs[1], y) for y in _node_ys(10)],
            [(xs[2], y) for y in _node_ys(8)],
            [(xs[3], y) for y in _node_ys(10)],
        ]

        # Header labels per layer
        headers = [("IN", "784"), ("L1", "256"), ("L2", "128"), ("OUT", "10")]
        for idx, (lx, (name, cnt)) in enumerate(zip(xs, headers)):
            active_hdr = (self.anim_step >= idx) if self.anim_step >= 0 else False
            hdr_color = "#38BDF8" if active_hdr else "#CBD5E1"
            c.create_text(lx, 10, text=name, fill=hdr_color, font=("Segoe UI", 8, "bold"))
            c.create_text(lx, 20, text=f"({cnt})", fill="#64748B", font=("Consolas", 7))

        # Draw inter-layer ternary edges
        self._draw_layer_edges(
            c, coords[0], coords[1], in_vals, self.mirror.edges_in_l1,
            wave_active=(self.anim_step >= 1),
        )
        self._draw_layer_edges(
            c, coords[1], coords[2], l1_vals, self.mirror.edges_l1_l2,
            wave_active=(self.anim_step >= 2),
        )
        self._draw_layer_edges(
            c, coords[2], coords[3], l2_vals, self.mirror.edges_l2_l3,
            wave_active=(self.anim_step >= 3),
        )

        # Draw nodes on top of edges
        r_hidden = 7
        for i, (x, y) in enumerate(coords[0]):
            v = in_vals[i] if (self.anim_step < 0 or self.anim_step >= 0) else 0.0
            fill = _blend_hex("#1E293B", "#38BDF8", v)
            outline = "#7DD3FC" if (self.anim_step == 0 and v > 0.1) else "#475569"
            nid = c.create_oval(x - r_hidden, y - r_hidden, x + r_hidden, y + r_hidden, fill=fill, outline=outline, width=1.4)
            i0 = (i * 784) // 10
            i1 = ((i + 1) * 784) // 10 - 1
            self.node_records[nid] = f"Input px[{i0}..{i1}]: normalized peak={v*255:.0f}/255"

        for i, (x, y) in enumerate(coords[1]):
            show_v = l1_vals[i] if (self.anim_step < 0 or self.anim_step >= 1) else 0.0
            fill = _blend_hex("#1E293B", "#34D399", show_v)
            outline = "#6EE7B7" if (self.anim_step == 1 and show_v > 0.08) else "#475569"
            nid = c.create_oval(x - r_hidden, y - r_hidden, x + r_hidden, y + r_hidden, fill=fill, outline=outline, width=1.4)
            n0 = (i * 256) // 10
            n1 = ((i + 1) * 256) // 10 - 1
            self.node_records[nid] = f"Layer 1 (Q31) neurons[{n0}..{n1}]: act~{show_v*255:.0f}/255"

        for i, (x, y) in enumerate(coords[2]):
            show_v = l2_vals[i] if (self.anim_step < 0 or self.anim_step >= 2) else 0.0
            fill = _blend_hex("#1E293B", "#A78BFA", show_v)
            outline = "#C4B5FD" if (self.anim_step == 2 and show_v > 0.08) else "#475569"
            nid = c.create_oval(x - r_hidden, y - r_hidden, x + r_hidden, y + r_hidden, fill=fill, outline=outline, width=1.4)
            n0 = (i * 128) // 8
            n1 = ((i + 1) * 128) // 8 - 1
            self.node_records[nid] = f"Layer 2 (Q31) neurons[{n0}..{n1}]: act~{show_v*255:.0f}/255"

        r_out = 8
        for digit, (x, y) in enumerate(coords[3]):
            is_winner = self.fpga_digit == digit and self.fpga_scores is not None
            if is_winner:
                fill = "#22C55E"
                outline = "#FACC15"
                txt_col = "#052E16"
                width = 2.2
            elif self.fpga_scores is not None:
                fill = _blend_hex("#1E293B", "#38BDF8", out_vals[digit])
                outline = "#64748B"
                txt_col = "#F8FAFC"
                width = 1.2
            else:
                fill = "#334155" if self.anim_step == 3 else "#1E293B"
                outline = "#F59E0B" if self.anim_step == 3 else "#475569"
                txt_col = "#CBD5E1"
                width = 1.2
            nid = c.create_oval(x - r_out, y - r_out, x + r_out, y + r_out, fill=fill, outline=outline, width=width)
            tid = c.create_text(x, y, text=str(digit), fill=txt_col, font=("Consolas", 8, "bold"))
            score_txt = f"{self.fpga_scores[digit]}" if self.fpga_scores is not None else "pending FPGA"
            msg = f"Output Digit {digit}: INT16 score = {score_txt}" + (" [ARGMAX WINNER]" if is_winner else "")
            self.node_records[nid] = msg
            self.node_records[tid] = msg

    def _draw_layer_edges(self, canvas, src_coords, dst_coords, src_vals, weight_grid, wave_active):
        for di, (dx, dy) in enumerate(dst_coords):
            for si, (sx, sy) in enumerate(src_coords):
                w_val = weight_grid[di][si] if weight_grid is not None else (0.12 if (si + di) % 3 == 0 else (-0.12 if (si + di) % 5 == 0 else 0.0))
                if abs(w_val) < 0.02:
                    continue
                sv = src_vals[si] if si < len(src_vals) else 0.0
                strength = sv * min(1.0, abs(w_val) * 5.0)
                if wave_active and strength > 0.08:
                    col = "#10B981" if w_val > 0 else "#F97316"
                    width = 1.2 + min(1.6, strength * 1.4)
                else:
                    # Keep canvas uncluttered by drawing only structural or active ternary connections
                    if abs(w_val) < 0.055 and weight_grid is not None:
                        continue
                    col = "#1E293B"
                    width = 1.0
                canvas.create_line(sx, sy, dx, dy, fill=col, width=width)

    def render_output_bars(self):
        c = self.out_canvas
        c.delete("all")
        w = 116
        h = 230
        row_h = (h - 10) / 10.0

        scores = self.fpga_scores
        max_abs = max(1, max((abs(s) for s in scores), default=1)) if scores is not None else 1

        for d in range(10):
            y0 = 5 + d * row_h
            ymid = y0 + row_h / 2.0
            is_winner = (scores is not None) and (self.fpga_digit == d)
            if is_winner:
                c.create_rectangle(2, y0 + 1, w - 2, y0 + row_h - 1, fill="#064E3B", outline="#22C55E", width=1.2)

            lbl_col = "#4ADE80" if is_winner else "#CBD5E1"
            c.create_text(10, ymid, text=f"{d}", fill=lbl_col, font=("Consolas", 8, "bold"))

            bar_x0 = 20
            bar_max_w = 46
            c.create_rectangle(bar_x0, y0 + 5, bar_x0 + bar_max_w, y0 + row_h - 5, fill="#1E293B", outline="")

            if scores is not None:
                val = scores[d]
                frac = min(1.0, abs(val) / max_abs)
                fill_w = max(2, int(round(frac * bar_max_w)))
                if is_winner:
                    bar_col = "#22C55E"
                elif val >= 0:
                    bar_col = "#38BDF8"
                else:
                    bar_col = "#F97316"
                c.create_rectangle(bar_x0, y0 + 5, bar_x0 + fill_w, y0 + row_h - 5, fill=bar_col, outline="")
                val_txt = f"{val:+d}" if val != 0 else "0"
                val_col = "#86EFAC" if is_winner else ("#E2E8F0" if val >= 0 else "#FDBA74")
                c.create_text(w - 6, ymid, anchor="e", text=val_txt, fill=val_col, font=("Consolas", 8))
            else:
                c.create_text(w - 6, ymid, anchor="e", text="—", fill="#64748B", font=("Consolas", 8))


class TNNGui:
    def __init__(self, root):
        self.root = root
        self.root.title("TNN_MAC | FPGA MNIST Classifier")

        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        win_w = min(1220, max(980, screen_w - 40))
        win_h = min(700, max(600, screen_h - 60))
        self.root.geometry(f"{win_w}x{win_h}+10+10")
        self.root.minsize(960, 560)

        self.ser = None
        self.serial_lock = threading.Lock()
        self.events = queue.Queue()
        self.reader_thread = None
        self.reader_stop = threading.Event()
        self.parser = ResultPacketParser()
        self.mirror_model = HardwareMirrorModel()

        self.drawing = Image.new("L", (CANVAS_SIZE, CANVAS_SIZE), 0)
        self.draw = ImageDraw.Draw(self.drawing)
        self.last_xy = None
        self.brush_width = 17
        self.preview_photo = None
        self.prepared_image = None

        default_exports = os.path.abspath(
            os.path.join(os.path.dirname(__file__), "..", "notebooks", "exports")
        )
        initial_dir = default_exports if os.path.isdir(default_exports) else ""

        self.model_dir = tk.StringVar(value=initial_dir)
        self.port_var = tk.StringVar(value="")
        self.status_var = tk.StringVar(value="Connect the FT232RL USB-UART adapter.")
        self.progress_var = tk.StringVar(value="No model loaded.")
        self.result_status_var = tk.StringVar(value="Ready. Load model, upload digit, arm, and run.")
        self.predicted_digit_var = tk.StringVar(value="?")

        self.model_loaded = False
        self.activations_uploaded = False
        self.result_armed = False
        self.inference_pending = False
        self.inference_seq = 0
        self.inference_start_ts = 0.0

        self._build_ui()
        self._try_load_visual_weights()
        self.refresh_ports()
        self.root.after(50, self._process_events)
        self.root.protocol("WM_DELETE_WINDOW", self.close)

    def _build_ui(self):
        shell = ttk.Frame(self.root)
        shell.pack(fill="both", expand=True)
        shell.rowconfigure(0, weight=1)
        shell.columnconfigure(0, weight=1)

        self.scroll_canvas = tk.Canvas(shell, highlightthickness=0)
        v_scroll = ttk.Scrollbar(shell, orient="vertical", command=self.scroll_canvas.yview)
        h_scroll = ttk.Scrollbar(shell, orient="horizontal", command=self.scroll_canvas.xview)
        self.scroll_canvas.configure(yscrollcommand=v_scroll.set, xscrollcommand=h_scroll.set)

        self.scroll_canvas.grid(row=0, column=0, sticky="nsew")
        v_scroll.grid(row=0, column=1, sticky="ns")
        h_scroll.grid(row=1, column=0, sticky="ew")

        outer = ttk.Frame(self.scroll_canvas, padding=8)
        self.canvas_window = self.scroll_canvas.create_window((0, 0), window=outer, anchor="nw")

        def _sync_scrollregion(_event=None):
            self.scroll_canvas.configure(scrollregion=self.scroll_canvas.bbox("all"))

        def _sync_width(event):
            req_w = outer.winfo_reqwidth()
            self.scroll_canvas.itemconfigure(self.canvas_window, width=max(event.width, req_w))

        outer.bind("<Configure>", _sync_scrollregion)
        self.scroll_canvas.bind("<Configure>", _sync_width)

        # Header
        header_frame = ttk.Frame(outer)
        header_frame.pack(fill="x", pady=(0, 5))
        ttk.Label(
            header_frame,
            text="TNN_MAC — FPGA MNIST Classifier (L1 → L2 → L3 → Argmax)",
            font=("Segoe UI", 13, "bold"),
        ).pack(side="left")
        self.baud_label = ttk.Label(
            header_frame,
            text=f"{BAUD_RATE} baud · 8-N-1",
            foreground="#555",
        )
        self.baud_label.pack(side="right")

        # 1. UART connection
        connection = ttk.LabelFrame(outer, text="1. UART connection", padding=5)
        connection.pack(fill="x", pady=(0, 6))
        ttk.Label(connection, text="Serial port:").pack(side="left")
        self.port_combo = ttk.Combobox(connection, textvariable=self.port_var, width=16, state="normal")
        self.port_combo.pack(side="left", padx=6)
        ttk.Button(connection, text="Refresh", command=self.refresh_ports).pack(side="left", padx=2)
        ttk.Button(connection, text="Connect", command=self.connect).pack(side="left", padx=2)
        ttk.Button(connection, text="Disconnect", command=self.disconnect).pack(side="left", padx=2)

        # Three-column body: Input Drawing/Preview | Controls & Results | Mid-Right NN Visualization
        body = ttk.Frame(outer)
        body.pack(fill="both", expand=True)
        body.columnconfigure(0, weight=0)
        body.columnconfigure(1, weight=0)
        body.columnconfigure(2, weight=1)
        body.rowconfigure(0, weight=1)

        left = ttk.Frame(body)
        left.grid(row=0, column=0, sticky="ns", padx=(0, 8))

        mid = ttk.Frame(body)
        mid.grid(row=0, column=1, sticky="ns", padx=(0, 8))

        # 2. Drawing area
        drawing_box = ttk.LabelFrame(left, text="2. Draw input digit", padding=5)
        drawing_box.pack(fill="x")
        self.canvas = tk.Canvas(
            drawing_box,
            width=CANVAS_SIZE,
            height=CANVAS_SIZE,
            bg="black",
            highlightthickness=1,
            highlightbackground="#777",
        )
        self.canvas.pack()
        self.canvas.bind("<Button-1>", self._pen_down)
        self.canvas.bind("<B1-Motion>", self._pen_move)
        self.canvas.bind("<ButtonRelease-1>", self._pen_up)

        controls = ttk.Frame(drawing_box)
        controls.pack(fill="x", pady=(5, 0))
        ttk.Button(controls, text="Clear", command=self.clear_drawing).pack(side="left")
        ttk.Label(controls, text="White on black", font=("Segoe UI", 8)).pack(side="right")

        # Preview box
        preview_box = ttk.LabelFrame(left, text="28×28 preprocessed input", padding=5)
        preview_box.pack(fill="x", pady=(6, 0))
        preview_row = ttk.Frame(preview_box)
        preview_row.pack(fill="x")

        preview_slot = tk.Frame(
            preview_row,
            width=PREVIEW_SIZE + 4,
            height=PREVIEW_SIZE + 4,
            bg="#1a1a1a",
            highlightthickness=1,
            highlightbackground="#777",
        )
        preview_slot.pack(side="left")
        preview_slot.pack_propagate(False)

        self.preview_label = tk.Label(
            preview_slot,
            text="Click\nPreview",
            bg="#1a1a1a",
            fg="#cccccc",
            font=("Segoe UI", 8),
        )
        self.preview_label.pack(fill="both", expand=True)

        preview_ctrl = ttk.Frame(preview_row)
        preview_ctrl.pack(side="left", fill="both", expand=True, padx=(6, 0))
        ttk.Button(preview_ctrl, text="Preview / prepare", command=self.preview_input).pack(anchor="w")
        ttk.Label(
            preview_ctrl,
            text="20×20 centered\nin 28×28 UINT8",
            foreground="#555",
            font=("Segoe UI", 8),
        ).pack(anchor="w", pady=(5, 0))

        # 3. Model loading
        model_box = ttk.LabelFrame(mid, text="3. Load trained model (all layers)", padding=5)
        model_box.pack(fill="x", pady=(0, 6))
        model_row = ttk.Frame(model_box)
        model_row.pack(fill="x")
        ttk.Entry(model_row, textvariable=self.model_dir, width=22).pack(side="left", fill="x", expand=True)
        ttk.Button(model_row, text="Browse", command=self.choose_model_dir).pack(side="left", padx=(4, 0))
        self.load_model_button = ttk.Button(
            model_row, text="Load weights + biases", command=self.load_model
        )
        self.load_model_button.pack(side="left", padx=(4, 0))
        ttk.Label(model_box, textvariable=self.progress_var, wraplength=350, font=("Segoe UI", 8)).pack(
            anchor="w", pady=(4, 0)
        )

        # 4. Activation upload & run inference
        upload_box = ttk.LabelFrame(mid, text="4. Upload image and run full inference", padding=5)
        upload_box.pack(fill="x", pady=(0, 6))
        btn_row = ttk.Frame(upload_box)
        btn_row.pack(fill="x")
        self.upload_button = ttk.Button(
            btn_row, text="1. Upload activations", command=self.upload_activations
        )
        self.upload_button.pack(side="left", padx=(0, 4))
        self.arm_button = ttk.Button(
            btn_row, text="2. Arm receiver", command=self.arm_results
        )
        self.arm_button.pack(side="left", padx=(0, 4))
        self.run_button = ttk.Button(
            btn_row, text="3. Run Inference (START)", command=self.run_inference, state="disabled"
        )
        self.run_button.pack(side="left")
        ttk.Label(
            upload_box,
            text="Uploads 784 pixels (CMD 0x06), arms receiver, triggers CMD 0x05.",
            foreground="#1565C0",
            wraplength=350,
            font=("Segoe UI", 8),
        ).pack(anchor="w", pady=(4, 0))

        # 5. Results
        result_box = ttk.LabelFrame(mid, text="5. FPGA Inference Results", padding=5)
        result_box.pack(fill="both", expand=True)

        top_result_row = ttk.Frame(result_box)
        top_result_row.pack(fill="x", pady=(0, 5))

        pred_box = ttk.LabelFrame(top_result_row, text="Predicted", padding=4)
        pred_box.pack(side="left", fill="y", padx=(0, 6))
        self.pred_digit_display = ttk.Label(
            pred_box,
            textvariable=self.predicted_digit_var,
            font=("Segoe UI", 28, "bold"),
            foreground="#1565C0",
            width=2,
            anchor="center",
        )
        self.pred_digit_display.pack(expand=True, padx=4)

        scores_frame = ttk.LabelFrame(top_result_row, text="Class Scores (INT16)", padding=4)
        scores_frame.pack(side="left", fill="both", expand=True)
        self.score_labels = []
        scores_grid = ttk.Frame(scores_frame)
        scores_grid.pack(fill="x")
        for i in range(10):
            lbl = ttk.Label(scores_grid, text=f"{i}: —", font=("Consolas", 8), width=9)
            lbl.grid(row=i // 5, column=i % 5, padx=2, pady=1, sticky="w")
            self.score_labels.append(lbl)

        status_frame = ttk.LabelFrame(result_box, text="Hardware Status", padding=4)
        status_frame.pack(fill="x", pady=(0, 5))
        status_grid = ttk.Frame(status_frame)
        status_grid.pack(fill="x")

        self.hw_status_vars = {}
        self.hw_status_labels = {}
        self.hw_flag_bits = [
            ("Framing", "uart_framing_error", 0),
            ("CRC Err", "packet_crc_error", 1),
            ("Len Err", "packet_length_error", 2),
            ("Wt Rej", "load_packet_rejected", 3),
            ("Bias Rej", "bias_packet_rejected", 4),
            ("Act Rej", "activation_packet_rejected", 5),
            ("Inv Wt", "invalid_weight_seen", 6),
            ("Overflow", "result_capture_overflow", 7),
        ]

        for i, (label, var_name, _bit) in enumerate(self.hw_flag_bits):
            row = i // 4
            col = i % 4
            ttk.Label(status_grid, text=f"{label}:", font=("Consolas", 8)).grid(
                row=row, column=col * 2, sticky="w", padx=(4, 1), pady=1
            )
            var = tk.StringVar(value="0")
            self.hw_status_vars[var_name] = var
            val_lbl = ttk.Label(
                status_grid, textvariable=var, font=("Consolas", 8, "bold"), foreground="#2E7D32", width=2
            )
            val_lbl.grid(row=row, column=col * 2 + 1, sticky="w", padx=(0, 6), pady=1)
            self.hw_status_labels[var_name] = val_lbl

        debug_frame = ttk.LabelFrame(result_box, text="Inference Log", padding=4)
        debug_frame.pack(fill="both", expand=True)
        ttk.Label(debug_frame, textvariable=self.result_status_var, wraplength=340, font=("Segoe UI", 8)).pack(
            anchor="w"
        )

        log_row = ttk.Frame(debug_frame)
        log_row.pack(fill="both", expand=True, pady=(3, 0))
        self.result_text = tk.Text(
            log_row, height=4, width=42, state="disabled", font=("Consolas", 8), wrap="word"
        )
        log_scroll = ttk.Scrollbar(log_row, orient="vertical", command=self.result_text.yview)
        self.result_text.configure(yscrollcommand=log_scroll.set)
        self.result_text.pack(side="left", fill="both", expand=True)
        log_scroll.pack(side="right", fill="y")

        # 6. Mid-right live neural network visualization (Input Pane + Layers + Output Pane)
        self.visualizer = NeuralNetworkVisualizer(body, self.mirror_model)
        self.visualizer.frame.grid(row=0, column=2, sticky="nsew")

        footer = ttk.Label(self.root, textvariable=self.status_var, relief="sunken", anchor="w", padding=4)
        footer.pack(fill="x", side="bottom")

    def _try_load_visual_weights(self, folder=None):
        target = folder or self.model_dir.get().strip()
        if not target or not os.path.isdir(target):
            return
        try:
            banks, l2_banks, l3_banks, biases = load_model_hex_files(target)
            self.mirror_model.load_from_raw(banks, l2_banks, l3_banks, biases)
            self.visualizer.render_network()
        except Exception:
            pass

    def refresh_ports(self):
        ports = [p.device for p in list_ports.comports()]
        self.port_combo["values"] = ports
        if ports and not self.port_var.get():
            self.port_var.set(ports[0])
        self.status_var.set("Detected ports: " + (", ".join(ports) if ports else "none"))

    def connect(self):
        if self.ser and self.ser.is_open:
            return
        port = self.port_var.get().strip()
        if not port:
            messagebox.showerror("Serial port", "Select the FT232RL COM port first.")
            return
        try:
            self.ser = serial.Serial(port, BAUD_RATE, timeout=0.05, write_timeout=5)
            self.ser.reset_input_buffer()
            self.ser.reset_output_buffer()
            self.reader_stop.clear()
            self.reader_thread = threading.Thread(target=self._reader_loop, daemon=True)
            self.reader_thread.start()
            self.status_var.set(f"Connected to {port} at {BAUD_RATE} baud.")
        except Exception as exc:
            self.ser = None
            messagebox.showerror("Connection failed", str(exc))

    def disconnect(self):
        self.reader_stop.set()
        if self.ser:
            try:
                self.ser.close()
            except Exception:
                pass
        self.ser = None
        self.inference_pending = False
        self.status_var.set("Disconnected.")

    def _reader_loop(self):
        while not self.reader_stop.is_set():
            ser = self.ser
            if not ser or not ser.is_open:
                time.sleep(0.05)
                continue
            try:
                data = ser.read(256)
                if data:
                    for packet in self.parser.feed(data):
                        self.events.put(("result", packet))
            except Exception as exc:
                if not self.reader_stop.is_set():
                    self.events.put(("reader_error", str(exc)))
                break

    def _process_events(self):
        try:
            while True:
                event = self.events.get_nowait()
                kind = event[0]
                if kind == "result":
                    self._handle_result(*event[1])
                elif kind == "reader_error":
                    self.status_var.set("UART receive error: " + event[1])
                elif kind == "progress":
                    self.progress_var.set(event[1])
                    if "weights" in event[1].lower() or "biases" in event[1].lower():
                        self.visualizer.on_model_progress(event[1])
                elif kind == "status":
                    self.status_var.set(event[1])
                elif kind == "model_loaded":
                    self.model_loaded = True
                    self.progress_var.set(event[1])
                    self.status_var.set("Model weights and biases loaded to FPGA.")
                    self.load_model_button.configure(state="normal")
                    self.visualizer.on_model_loaded()
                elif kind == "upload_done":
                    self.activations_uploaded = True
                    self.status_var.set(event[1])
                    self.result_status_var.set("Activations uploaded. Click '2. Arm receiver'.")
                    self.upload_button.configure(state="normal")
                    self.visualizer.on_activations_uploaded()
                elif kind == "start_sent":
                    if self.inference_pending and event[1] == self.inference_seq:
                        self.status_var.set("START command sent. Waiting for FPGA result...")
                elif kind == "start_error":
                    if event[1] == self.inference_seq:
                        self.inference_pending = False
                        self.run_button.configure(state="normal")
                        self.status_var.set("Failed to send START command.")
                        self.visualizer.on_timeout()
                        messagebox.showerror("Run inference", event[2])
                elif kind == "model_error":
                    self.load_model_button.configure(state="normal")
                    messagebox.showerror("Model loading", event[1])
                elif kind == "upload_error":
                    self.upload_button.configure(state="normal")
                    messagebox.showerror("Activation upload", event[1])
        except queue.Empty:
            pass
        self.root.after(50, self._process_events)

    def _require_connection(self):
        if not self.ser or not self.ser.is_open:
            messagebox.showwarning("Not connected", "Connect the FT232RL serial port first.")
            return False
        return True

    def _send_packet(self, command, payload):
        packet = make_packet(command, payload)
        with self.serial_lock:
            if not self.ser or not self.ser.is_open:
                raise RuntimeError("Serial connection was closed.")
            self.ser.write(packet)
            self.ser.flush()
        time.sleep(0.001)

    def choose_model_dir(self):
        initial = self.model_dir.get().strip() or os.getcwd()
        folder = filedialog.askdirectory(
            title="Choose folder with layer*_bank*.hex and layer*_bias*.hex files",
            initialdir=initial if os.path.isdir(initial) else os.getcwd(),
        )
        if folder:
            self.model_dir.set(folder)
            self._try_load_visual_weights(folder)

    def load_model(self):
        if not self._require_connection():
            return
        folder = self.model_dir.get().strip()
        if not folder or not os.path.isdir(folder):
            messagebox.showerror("Model folder", "Choose the folder containing all layer export HEX files.")
            return

        try:
            banks, l2_banks, l3_banks, biases = load_model_hex_files(folder)
            self.mirror_model.load_from_raw(banks, l2_banks, l3_banks, biases)
        except Exception as exc:
            messagebox.showerror("Model files", str(exc))
            return

        self.load_model_button.configure(state="disabled")
        self.model_loaded = False
        threading.Thread(
            target=self._load_model_worker,
            args=(banks, l2_banks, l3_banks, biases),
            daemon=True,
        ).start()

    def _load_model_worker(self, banks, l2_banks, l3_banks, biases):
        try:
            total_packets = (
                sum((len(w) + 29) // 30 for w in banks)
                + sum((len(w) + 29) // 30 for w in l2_banks)
                + sum((len(w) + 29) // 30 for w in l3_banks)
                + (len(biases) + 14) // 15
            )
            sent = 0

            # L1 weights (base address 0)
            for bank_index, words in enumerate(banks):
                for start in range(0, len(words), 30):
                    chunk = words[start : start + 30]
                    payload = bytes((bank_index, start & 0xFF, (start >> 8) & 0xFF, len(chunk)))
                    payload += b"".join(w.to_bytes(2, "little") for w in chunk)
                    self._send_packet(CMD_LOAD_WEIGHTS, payload)
                    sent += 1
                    self.events.put((
                        "progress",
                        f"Loading L1 weights: bank {bank_index}, {min(start + len(chunk), len(words))}/{len(words)} ({sent}/{total_packets})",
                    ))

            # L2 weights (SPRAM offset 6272)
            for bank_index, words in enumerate(l2_banks):
                for start in range(0, len(words), 30):
                    chunk = words[start : start + 30]
                    addr = L2_BASE_ADDR + start
                    payload = bytes((bank_index, addr & 0xFF, (addr >> 8) & 0xFF, len(chunk)))
                    payload += b"".join(w.to_bytes(2, "little") for w in chunk)
                    self._send_packet(CMD_LOAD_WEIGHTS, payload)
                    sent += 1
                    self.events.put((
                        "progress",
                        f"Loading L2 weights: bank {bank_index}, {min(start + len(chunk), len(words))}/{len(words)} ({sent}/{total_packets})",
                    ))

            # L3 weights (bank 0 only, SPRAM offset 7296)
            for bank_index, words in enumerate(l3_banks):
                for start in range(0, len(words), 30):
                    chunk = words[start : start + 30]
                    addr = L3_BASE_ADDR + start
                    payload = bytes((bank_index, addr & 0xFF, (addr >> 8) & 0xFF, len(chunk)))
                    payload += b"".join(w.to_bytes(2, "little") for w in chunk)
                    self._send_packet(CMD_LOAD_WEIGHTS, payload)
                    sent += 1
                    self.events.put((
                        "progress",
                        f"Loading L3 weights: bank {bank_index}, {min(start + len(chunk), len(words))}/{len(words)} ({sent}/{total_packets})",
                    ))

            # All 394 biases (L1 0..255, L2 256..383, L3 384..393)
            for start in range(0, len(biases), 15):
                chunk = biases[start : start + 15]
                payload = bytes((start & 0xFF, (start >> 8) & 0xFF, len(chunk)))
                payload += b"".join(v.to_bytes(4, "little") for v in chunk)
                self._send_packet(CMD_LOAD_BIASES, payload)
                sent += 1
                self.events.put((
                    "progress",
                    f"Loading biases: {min(start + len(chunk), len(biases))}/{len(biases)} ({sent}/{total_packets})",
                ))

            self.events.put((
                "model_loaded",
                f"All weights ({sum(len(w) for w in banks + l2_banks + l3_banks)} words) and {len(biases)} biases transmitted ({sent} packets).",
            ))
        except Exception as exc:
            self.events.put(("model_error", str(exc)))

    def preview_input(self):
        prepared = make_mnist_image(self.drawing)
        enlarged = prepared.resize((PREVIEW_SIZE, PREVIEW_SIZE), Image.Resampling.NEAREST)
        self.preview_photo = ImageTk.PhotoImage(enlarged)
        self.preview_label.configure(image=self.preview_photo, text="")
        self.prepared_image = prepared
        self.visualizer.set_input_image(
            prepared, stage_note="Input prepared (28×28 UINT8) — upload activations when ready."
        )
        self.status_var.set("Input prepared as 28×28 grayscale, row-major UINT8 (0=black, 255=white).")

    def upload_activations(self):
        if not self._require_connection():
            return
        if not self.model_loaded:
            messagebox.showinfo(
                "Load model first",
                "Click 'Load weights + biases' before uploading the digit.",
            )
            return
        prepared = make_mnist_image(self.drawing)
        if prepared.getbbox() is None:
            messagebox.showwarning("Empty canvas", "Draw a digit before uploading.")
            return
        self.prepared_image = prepared
        self.preview_input()
        values = list(prepared.tobytes())
        self.upload_button.configure(state="disabled")
        self.run_button.configure(state="disabled")
        self.activations_uploaded = False
        self.result_armed = False
        self.inference_pending = False
        self.parser = ResultPacketParser()
        self._clear_result_text()
        self._clear_scores()
        self._update_hw_status(0)
        self.predicted_digit_var.set("?")
        self.visualizer.set_input_image(prepared, stage_note="Uploading 784 UINT8 activations via CMD 0x06...")
        threading.Thread(target=self._upload_worker, args=(values,), daemon=True).start()

    def _upload_worker(self, values):
        try:
            packets = 0
            for start in range(0, ACTIVATION_COUNT, 61):
                chunk = values[start : start + 61]
                payload = bytes((start & 0xFF, (start >> 8) & 0xFF, len(chunk))) + bytes(chunk)
                self._send_packet(CMD_LOAD_ACTIVATIONS, payload)
                packets += 1
                self.events.put((
                    "progress",
                    f"Uploading image: {min(start + len(chunk), 784)}/784 activations ({packets}/13 packets)",
                ))
            self.events.put((
                "upload_done",
                "784 activation bytes transmitted in 13 packets. Click '2. Arm receiver', then '3. Run Inference'.",
            ))
        except Exception as exc:
            self.events.put(("upload_error", str(exc)))

    def arm_results(self):
        if not self._require_connection():
            return
        if not self.activations_uploaded:
            messagebox.showwarning("No image uploaded", "Upload the 784 input activations first.")
            return
        with self.serial_lock:
            try:
                self.ser.reset_input_buffer()
            except Exception:
                pass
        self.parser = ResultPacketParser()
        self.result_armed = True
        self.inference_pending = False
        self.run_button.configure(state="normal")
        self.result_status_var.set("Receiver armed. Click '3. Run Inference (START)'.")
        self._set_result_text("Receiver armed and waiting for START...\n")
        self._clear_scores()
        self.predicted_digit_var.set("?")
        self.status_var.set("Receiver armed. Click '3. Run Inference (START)'.")

    def run_inference(self):
        if not self._require_connection():
            return
        if not self.result_armed:
            messagebox.showwarning("Not armed", "Click '2. Arm receiver' first.")
            return
        if self.inference_pending:
            return

        self.inference_seq += 1
        seq = self.inference_seq
        self.inference_pending = True
        self.inference_start_ts = time.perf_counter()
        self.run_button.configure(state="disabled")
        self.result_status_var.set("Sending START (0x05) and waiting for FPGA response...")
        self.status_var.set("Sending START command (0x05) via UART...")
        self._set_result_text("Sending CMD 0x05 START to FPGA...\n")
        self.visualizer.start_inference_wave(self.root)

        self.root.after(INFERENCE_TIMEOUT_MS, lambda s=seq: self._on_inference_timeout(s))
        threading.Thread(target=self._start_worker, args=(seq,), daemon=True).start()

    def _start_worker(self, seq):
        try:
            self._send_packet(CMD_START_INFERENCE, bytes([0x00]))
            self.events.put(("start_sent", seq))
        except Exception as exc:
            self.events.put(("start_error", seq, str(exc)))

    def _on_inference_timeout(self, seq):
        if self.inference_pending and seq == self.inference_seq:
            self.inference_pending = False
            self.run_button.configure(state="normal")
            msg = (
                f"Timed out after {INFERENCE_TIMEOUT_MS // 1000}s waiting for FPGA CMD 0x84 response.\n"
                "Check UART wiring (FPGA RX=pin 46, TX=pin 45, GND), active-high rst (pin 47 -> GND), and bitstream."
            )
            self.result_status_var.set("Inference timed out (no response from FPGA).")
            self._set_result_text(msg)
            self.status_var.set("Inference timed out. Button re-enabled.")
            self.visualizer.on_timeout()

    def _handle_result(self, *args):
        if not self.result_armed:
            return
        if args[0] == "final":
            predicted_digit = args[1]
            class_scores = args[2]
            hw_status_flags = args[3] if len(args) > 3 else 0

            elapsed_ms = (time.perf_counter() - self.inference_start_ts) * 1000.0 if self.inference_pending else 0.0
            self.inference_pending = False
            self.run_button.configure(state="normal")

            self.predicted_digit_var.set(str(predicted_digit))
            self.pred_digit_display.configure(foreground="#2E7D32")
            self._update_scores(class_scores, predicted_digit)
            self._update_hw_status(hw_status_flags)

            self.result_status_var.set(
                f"Inference complete in {elapsed_ms:.1f} ms — Predicted Digit: {predicted_digit}"
            )
            score_summary = "  ".join(f"{i}:{s}" for i, s in enumerate(class_scores))
            self._set_result_text(
                f"Predicted digit : {predicted_digit}\n"
                f"Round-trip time : {elapsed_ms:.1f} ms\n"
                f"HW status flags : 0x{hw_status_flags:02X}\n"
                f"Class scores    : {score_summary}\n"
            )
            self.status_var.set(f"FPGA inference complete: predicted digit = {predicted_digit}")
            self.visualizer.on_fpga_result(predicted_digit, class_scores, elapsed_ms)

    def _update_scores(self, class_scores, highlight_digit=None):
        for i, score in enumerate(class_scores):
            fg = "#2E7D32" if i == highlight_digit else "#000000"
            self.score_labels[i].configure(text=f"{i}:{score:>6d}", foreground=fg)

    def _clear_scores(self):
        for i, lbl in enumerate(self.score_labels):
            lbl.configure(text=f"{i}: —", foreground="#000000")

    def _update_hw_status(self, flags: int):
        for _label, var_name, bit in self.hw_flag_bits:
            active = 1 if (flags & (1 << bit)) else 0
            self.hw_status_vars[var_name].set(str(active))
            self.hw_status_labels[var_name].configure(
                foreground="#C62828" if active else "#2E7D32"
            )

    def _set_result_text(self, text):
        self.result_text.configure(state="normal")
        self.result_text.delete("1.0", "end")
        self.result_text.insert("1.0", text)
        self.result_text.configure(state="disabled")

    def _clear_result_text(self):
        self._set_result_text("No results yet.")

    def _pen_down(self, event):
        self.last_xy = (event.x, event.y)
        r = self.brush_width // 2
        self.draw.ellipse((event.x - r, event.y - r, event.x + r, event.y + r), fill=255)
        self.canvas.create_oval(
            event.x - r, event.y - r, event.x + r, event.y + r, fill="white", outline="white"
        )

    def _pen_move(self, event):
        if self.last_xy is None:
            return
        x0, y0 = self.last_xy
        x1, y1 = event.x, event.y
        self.draw.line((x0, y0, x1, y1), fill=255, width=self.brush_width)
        r = self.brush_width // 2
        self.draw.ellipse((x1 - r, y1 - r, x1 + r, y1 + r), fill=255)
        self.canvas.create_line(
            x0, y0, x1, y1, fill="white", width=self.brush_width, capstyle=tk.ROUND, smooth=True
        )
        self.last_xy = (x1, y1)

    def _pen_up(self, _event):
        self.last_xy = None
        self.visualizer.set_input_image(make_mnist_image(self.drawing))

    def clear_drawing(self):
        self.drawing = Image.new("L", (CANVAS_SIZE, CANVAS_SIZE), 0)
        self.draw = ImageDraw.Draw(self.drawing)
        self.canvas.delete("all")
        self.preview_label.configure(image="", text="Click\nPreview")
        self.preview_photo = None
        self.visualizer.clear_visual()
        self.status_var.set("Canvas cleared.")

    def close(self):
        self.disconnect()
        self.root.destroy()


def main():
    root = tk.Tk()
    try:
        style = ttk.Style()
        if "vista" in style.theme_names():
            style.theme_use("vista")
    except Exception:
        pass
    TNNGui(root)
    root.mainloop()


if __name__ == "__main__":
    main()

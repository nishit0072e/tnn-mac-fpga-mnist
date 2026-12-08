# UART Communication Protocol Specification

<p align="center">
  <img src="images/uart_protocol_frames.png" alt="UART Protocol Frames" width="100%" />
</p>

## 1. Physical Link & Framing Envelope

- **Interface**: 3.3 V LVCMOS UART via external USB-UART bridge (`FT232RL`, common GND)
- **Serial Settings**: `115200 baud`, `8 data bits`, `No parity`, `1 stop bit` (`8-N-1`)
- **FPGA Sampling (`CLKS_PER_BIT = 104`)**: Matches internal `12 MHz` `SB_HFOSC` clock (`12,000,000 / 104 = 115,384.6 bps`, `+0.16%` baud error).
- **Endianness**: All multi-byte integer fields (`LEN`, addresses, biases, INT16 scores, CRC-16) are **little-endian**.
- **Maximum Decoder Payload**: `MAX_PAYLOAD_BYTES = 64` (keeps register footprint compact on iCE40 UP5K).

### Wire Frame Format

```text
+------------+----------+-----------+-----------+----------------------+----------+----------+
| Byte 0     | Byte 1   | Byte 2    | Byte 3    | Bytes 4 .. 4+LEN-1   | Byte N-2 | Byte N-1 |
+------------+----------+-----------+-----------+----------------------+----------+----------+
| SYNC (0xA5)| CMD      | LEN_LO    | LEN_HI    | PAYLOAD[LEN bytes]   | CRC_LO   | CRC_HI   |
+------------+----------+-----------+-----------+----------------------+----------+----------+
             |<----------------- CRC-16/CCITT-FALSE Scope ------------------->|
```

- **CRC Algorithm**: **CRC-16/CCITT-FALSE** (`polynomial = 0x1021`, `initial = 0xFFFF`, `no reflection`, `xorout = 0x0000`).
- **CRC Coverage**: Computed across `CMD`, `LEN_LO`, `LEN_HI`, and every `PAYLOAD` byte (excludes `SYNC 0xA5`).
- **Atomic Buffering**: `uart_packet_decoder` buffers the payload internally and asserts `packet_valid` + `payload_valid` only **after** validating the CRC. Load controllers hold `payload_ready = 0` while idle to back-pressure byte 0 until their state machines advance.

---

## 2. Host -> FPGA Commands

| CMD | Module | Max Items / Pkt | Payload Format (Bytes 0 .. N-1) | Valid `LEN` Range |
| :---: | :--- | :---: | :--- | :---: |
| **`0x02`** | `tnn_weight_load_controller` | `30` 16-bit words | `bank (0..3)` \| `start_addr[15:0]` \| `word_cnt` \| `words[0..cnt-1]` (`16b LE`) | `4 .. 64` bytes (`4 + 2*cnt`) |
| **`0x03`** | `tnn_bias_load_controller` | `15` INT32 biases | `start_index[15:0]` \| `bias_cnt` \| `biases[0..cnt-1]` (`signed INT32 LE`) | `7 .. 63` bytes (`3 + 4*cnt`) |
| **`0x06`** | `tnn_activation_load_controller` | `61` UINT8 pixels | `start_index[15:0]` \| `pixel_cnt` \| `pixels[0..cnt-1]` (`UINT8`) | `4 .. 64` bytes (`3 + cnt`) |
| **`0x05`** | `tnn_start_controller` | — | No payload required (`LEN = 0`); drains payload safely before pulsing `start_pulse` | `0+` bytes (typically `0`) |

### Typical Full Inference Sequence

```mermaid
sequenceDiagram
    autonumber
    participant GUI as Host GUI (tnn_mac_gui.py)
    participant DEC as uart_packet_decoder
    participant MEM as SPRAM Weights / Bias EBR / Buf A
    participant ENG as Sequencer + Engine + Argmax
    participant TX as tnn_result_uart_final

    Note over GUI,MEM: One-time model initialization (~320 KB packed weights & biases)
    GUI->>DEC: CMD 0x02 (L1 @ 0, L2 @ 6272, L3 @ 7296 across banks 0..3)
    DEC->>MEM: Write 16-bit packed words into SB_SPRAM256KA
    GUI->>DEC: CMD 0x03 (394 signed INT32 biases -> addr 0..393)
    DEC->>MEM: Write INT32 biases into 512x32 EBR

    Note over GUI,TX: Per-image inference cycle
    GUI->>DEC: 13x CMD 0x06 packets (784 UINT8 pixels -> Buf A)
    DEC->>MEM: Store pixels [0..783]
    GUI->>DEC: CMD 0x05 (START, LEN=0)
    DEC->>ENG: Pulse start_combined (1 clock)
    ENG->>ENG: L1 (784->256) -> L2 (256->128) -> L3 (128->10) -> Argmax
    ENG->>TX: l3_score_valid[0..9] + predicted_digit + hw_status_flags
    TX-->>GUI: CMD 0x84 (29 bytes: prediction + 10x INT16 logits + flags + CRC16)
```

---

## 3. FPGA -> Host Response (`CMD 0x84`)

When `tnn_argmax` latches `predicted_digit`, `tnn_result_uart_final` transmits a fixed **29-byte** (`LEN = 23`) response packet:

| Byte Offset | Field | Width | Description |
| :---: | :--- | :---: | :--- |
| `0` | `SYNC` | 1 B | `0xA5` |
| `1` | `CMD` | 1 B | `0x84` (`CMD_RESULT_FINAL`) |
| `2 .. 3` | `LEN` | 2 B | `23` (`0x17, 0x00` little-endian) |
| `4` | `predicted_digit` | 1 B | Unsigned `0..9` (`tnn_argmax` winner across `INT19` logits) |
| `5 .. 24` | `class_scores[0..9]` | 20 B | `10 x` signed `INT16` (`little-endian`, saturated to `[-32768, 32767]`) |
| `25` | `hw_status_flags` | 1 B | Sticky hardware diagnostic flags (see bitfield below) |
| `26` | `reserved` | 1 B | `0x00` |
| `27 .. 28` | `CRC16` | 2 B | `CRC-16/CCITT-FALSE` over bytes `1 .. 26` (`LE`) |

---

## 4. Sticky `hw_status_flags` Bitmask (Byte 25)

All flags latch high until a hardware reset (`rst_internal`):

| Bit | Mask | Signal in RTL | Meaning |
| :---: | :---: | :--- | :--- |
| `0` | `0x01` | `uart_framing_error` | Missing stop bit detected on `uart_rx_pin` |
| `1` | `0x02` | `packet_crc_error` | Incoming packet failed CRC-16/CCITT-FALSE check |
| `2` | `0x04` | `packet_length_error` | Incoming packet declared `LEN > 64` |
| `3` | `0x08` | `load_packet_rejected` | Malformed `CMD 0x02` weight header/bounds |
| `4` | `0x10` | `bias_packet_rejected` | Malformed `CMD 0x03` bias header/bounds |
| `5` | `0x20` | `activation_packet_rejected` | Malformed `CMD 0x06` pixel header/bounds |
| `6` | `0x40` | `invalid_weight_seen` | Reserved `2'b11` ternary code encountered by `ternary_mac` |
| `7` | `0x80` | `result_capture_overflow` | L3 score arrival outside idle capture window |

import numpy as np
import os

EXPORT_DIR = r'notebooks/exports'

def write_hex(arr, path, bits=16):
    with open(path, 'w') as f:
        for val in arr.flatten():
            if bits == 32 and val < 0:
                val = (1 << 32) + val
            f.write(f'{val:0{bits//4}X}\n')

def write_bias(arr, path):
    with open(path, 'w') as f:
        for v in arr:
            if v < 0:
                v = (1 << 32) + v
            f.write(f'{v:08X}\n')

# --- Layer 2 weights (packed) ---
l2_packed = np.load(os.path.join(EXPORT_DIR, 'layer2_weights_packed.npy'))  # uint8
l2_words = l2_packed.reshape(-1, 2).view(np.uint16).flatten()  # 4096 words (1024 per bank)
for b in range(4):
    np.savetxt(os.path.join(EXPORT_DIR, f'layer2_bank{b}.hex'), l2_words[b*1024:(b+1)*1024], fmt='%04X')

# --- Layer 3 weights ---
l3_packed = np.load(os.path.join(EXPORT_DIR, 'layer3_weights_packed.npy'))
l3_words = l3_packed.reshape(-1, 2).view(np.uint16).flatten()  # 160 words
np.savetxt(os.path.join(EXPORT_DIR, 'layer3_bank0.hex'), l3_words, fmt='%04X')

# --- Biases (INT32) ---
l2_bias = np.load(os.path.join(EXPORT_DIR, 'layer2_bias_int32.npy'))
l3_bias = np.load(os.path.join(EXPORT_DIR, 'layer3_bias_int32.npy'))

def write_bias(arr, path):
    with open(path, 'w') as f:
        for v in arr:
            if v < 0:
                v = (1 << 32) + v
            f.write(f'{v:08X}\n')

write_bias(l2_bias, os.path.join(EXPORT_DIR, 'layer2_biases.hex'))
write_bias(l3_bias, os.path.join(EXPORT_DIR, 'layer3_biases.hex'))

print('All HEX files generated!')
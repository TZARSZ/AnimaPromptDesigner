import csv
import os
import sys
import numpy as np
from PIL import Image
import onnxruntime as ort
if hasattr(ort, "preload_dlls"):
    ort.preload_dlls()

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL_PATH = os.path.join(HERE, "model.onnx")
TAGS_PATH = os.path.join(HERE, "selected_tags.csv")

GENERAL_THRESH = 0.35
CHAR_THRESH = 0.75

def load_tags(csv_path):
    ratings, general, character = [], [], []
    with open(csv_path, newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        for row in reader:
            cat = row["category"]
            name = row["name"]
            if cat == "9":
                ratings.append(name)
            elif cat == "0":
                general.append(name)
            elif cat == "4":
                character.append(name)
    return ratings, general, character

def preprocess(img_path, size):
    img = Image.open(img_path).convert("RGBA")
    bg = Image.new("RGBA", img.size, (255, 255, 255, 255))
    bg.alpha_composite(img)
    rgb = bg.convert("RGB")

    max_dim = max(rgb.size)
    padded = Image.new("RGB", (max_dim, max_dim), (255, 255, 255))
    padded.paste(rgb, ((max_dim - rgb.width) // 2, (max_dim - rgb.height) // 2))

    if max_dim != size:
        padded = padded.resize((size, size), Image.BICUBIC)

    arr = np.asarray(padded, dtype=np.float32)
    arr = arr[:, :, ::-1]  # RGB -> BGR for WD models
    return np.expand_dims(arr, axis=0)

def main():
    if len(sys.argv) < 2:
        print("Usage: python tag_image.py <image_path> [general_threshold] [char_threshold]", file=sys.stderr)
        sys.exit(1)

    img_path = sys.argv[1]
    gen_th = float(sys.argv[2]) if len(sys.argv) > 2 else GENERAL_THRESH
    char_th = float(sys.argv[3]) if len(sys.argv) > 3 else CHAR_THRESH

    sess = ort.InferenceSession(MODEL_PATH, providers=["CUDAExecutionProvider", "CPUExecutionProvider"])
    input_meta = sess.get_inputs()[0]
    size = input_meta.shape[1]

    img_tensor = preprocess(img_path, size)
    probs = sess.run(None, {input_meta.name: img_tensor})[0][0]

    ratings, general, character = load_tags(TAGS_PATH)
    r_len, g_len = len(ratings), len(general)

    rating_probs = probs[:r_len]
    top_rating = ratings[int(np.argmax(rating_probs))]

    gen_hits = [
        (general[i], float(probs[r_len + i]))
        for i in range(g_len)
        if probs[r_len + i] >= gen_th
    ]
    gen_hits.sort(key=lambda x: x[1], reverse=True)

    char_hits = [
        (character[i], float(probs[r_len + g_len + i]))
        for i in range(len(character))
        if probs[r_len + g_len + i] >= char_th
    ]
    char_hits.sort(key=lambda x: x[1], reverse=True)

    print(f"RATING: {top_rating}")
    if char_hits:
        print("CHARACTER: " + ", ".join(t for t, _ in char_hits))
    print("GENERAL: " + ", ".join(t for t, _ in gen_hits))

if __name__ == "__main__":
    main()

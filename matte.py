# Person cut-out for the free editor. Reads a video with ffmpeg, finds the person in every frame with
# MediaPipe's free selfie segmentation, and writes a small grey "matte" video: white where the person is.
# The editor uses it to put effects BEHIND the person. Nothing is sent anywhere; it all runs on this machine.
#   python matte.py <source video> <matte out .mp4> [seek seconds] [length seconds]
# Exit 0 = matte written, 3 = no person steady enough in the picture (the editor then uses its normal effects).
import json
import os
import subprocess
import sys

import cv2
import numpy as np
import mediapipe as mp


def main():
    src, out = sys.argv[1], sys.argv[2]
    seek = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0
    length = float(sys.argv[4]) if len(sys.argv) > 4 else 0.0
    pre = ['-ss', '%.3f' % seek, '-t', '%.3f' % length] if seek > 0 and length > 0 else []
    probe = out + '.probe.png'
    subprocess.run(['ffmpeg', '-y', '-v', 'error'] + pre + ['-i', src, '-vf', 'scale=-2:480', '-frames:v', '1', probe], check=True)
    img = cv2.imread(probe)
    os.remove(probe)
    h, w = img.shape[:2]
    dec = subprocess.Popen(['ffmpeg', '-v', 'error'] + pre + ['-i', src, '-an', '-vf', 'setpts=PTS-STARTPTS,fps=30,scale=%d:%d' % (w, h),
                            '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], stdout=subprocess.PIPE)
    tmp = out + '.tmp.mp4'
    enc = subprocess.Popen(['ffmpeg', '-y', '-v', 'error', '-f', 'rawvideo', '-pix_fmt', 'gray', '-s', '%dx%d' % (w, h), '-r', '30', '-i', '-',
                            '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '12', '-pix_fmt', 'yuv420p', tmp], stdin=subprocess.PIPE)
    seg = mp.solutions.selfie_segmentation.SelfieSegmentation(model_selection=0)
    size = w * h * 3
    prev = None
    frames = 0
    good = 0
    cover = 0.0
    tops = []
    xs = []  # HOOKS7_1: where the person is across the frame, every 5th frame (-1 = nobody)
    heads = []  # WORDBAND_1: top of the person every 5th frame (-1 = nobody)
    bands = []  # WORDBAND_1: brightness of the background in 16 strips, every 5th frame
    while True:
        buf = dec.stdout.read(size)
        if len(buf) < size:
            break
        rgb = np.frombuffer(buf, np.uint8).reshape(h, w, 3)
        m = seg.process(rgb).segmentation_mask
        if m is None:
            m = np.zeros((h, w), np.float32)
        m = m.astype(np.float32)
        if prev is not None:
            m = 0.65 * m + 0.35 * prev  # steadier edge from frame to frame
        prev = m
        share = float((m > 0.5).mean())
        frames += 1
        cover += share
        if 0.04 <= share <= 0.8:
            good += 1
        rows = np.nonzero((m > 0.5).mean(axis=1) > 0.08)[0]
        if len(rows):
            tops.append(rows[0] / h)
        if frames % 5 == 1:
            cols = (m > 0.5).mean(axis=0)
            if 0.02 <= share <= 0.85 and cols.sum() > 0:
                xs.append(round(float((cols * np.arange(w)).sum() / cols.sum()) / w, 3))
            else:
                xs.append(-1)
            heads.append(round(float(rows[0] / h), 3) if len(rows) and 0.02 <= share <= 0.85 else -1)
            luma = rgb[:, :, 0] * 0.299 + rgb[:, :, 1] * 0.587 + rgb[:, :, 2] * 0.114
            bg = m <= 0.5
            row = []
            for b in range(16):
                y0, y1 = b * h // 16, (b + 1) * h // 16
                sel = bg[y0:y1]
                row.append(float(luma[y0:y1][sel].mean()) if sel.any() else -1.0)
            bands.append(row)
        # a tight edge: start the person a little further in and pull the edge in by one pixel, so no
        # light from the wall behind is carried onto the new background as a pale fringe round the hair
        hard = np.clip((m - 0.45) / 0.3, 0.0, 1.0)
        hard = cv2.erode(hard, np.ones((3, 3), np.uint8), iterations=1)
        hard = cv2.GaussianBlur(hard, (0, 0), 0.9)
        enc.stdin.write((hard * 255).astype(np.uint8).tobytes())
    enc.stdin.close()
    enc.wait()
    dec.wait()
    seg.close()
    steady = (good / frames) if frames else 0.0
    ok = frames >= 30 and steady >= 0.6
    print(json.dumps({'frames': frames, 'personFrames': good, 'steady': round(steady, 3), 'cover': round(cover / max(1, frames), 3), 'top': round(float(np.median(tops)) if tops else 0.3, 3), 'w': w, 'h': h, 'ok': ok, 'xs': xs, 'xstep': 5, 'heads': heads, 'bandL': [round(float(np.median([r[b] for r in bands if r[b] >= 0] or [128])), 1) for b in range(16)], 'bandLo': [round(float(np.percentile([r[b] for r in bands if r[b] >= 0] or [128], 15)), 1) for b in range(16)], 'bandHi': [round(float(np.percentile([r[b] for r in bands if r[b] >= 0] or [128], 85)), 1) for b in range(16)]}))
    if not ok:
        if os.path.exists(tmp):
            os.remove(tmp)
        sys.exit(3)
    os.replace(tmp, out)


if __name__ == '__main__':
    main()

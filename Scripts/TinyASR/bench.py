"""Run the Swift adapter on synthetic English speech. Usage: bench.py BINARY ASR VAD."""
import re
import resource
import subprocess
import sys
import tempfile

def words(text):
    return re.findall("[a-z0-9]+", text.lower())

def edits(reference, hypothesis):
    row = list(range(len(hypothesis) + 1))
    for i, left in enumerate(reference):
        current = [i + 1]
        for j, right in enumerate(hypothesis):
            current.append(min(row[j] + (left != right), row[j+1] + 1, current[-1] + 1))
        row = current
    return row[-1]

wrong = total = 0
for text in ("Please put the red book on the table and close the door.",
             "What time does the next train leave for London?",
             "Add milk eggs and bread to my shopping list."):
    with tempfile.TemporaryDirectory() as directory:
        pcm = directory + "/speech.pcm"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"flite=text='{text}':voice=slt",
                        "-af", "apad=pad_dur=3", "-ar", "16000", "-f", "f32le", pcm], check=True)
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        output = subprocess.check_output([*sys.argv[1:], pcm], text=True)
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        print(text, output, "CPU seconds", after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime,
              "peak child KiB (Linux)", after.ru_maxrss)
        wrong += edits(words(text), words(output.split("final ")[1].splitlines()[0]))
        total += len(words(text))
print("WER", wrong, "/", total)

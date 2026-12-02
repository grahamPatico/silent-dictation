# Silent Dictation

> **Forked from [oliverbhull/silent-dictation](https://github.com/oliverbhull/silent-dictation) by Oliver Hull.** All the AirPods motion recognition is his work. This fork adds camera lip tracking, camera-only mode, sensor fusion, continual calibration, and a text box for the recognized phrases. See [Camera fork](#camera-fork) below.

A standalone macOS 14+ prototype for recognizing a small vocabulary from AirPods motion. It keeps the dataset and models under `~/Library/Application Support/Silent Dictation/`.

## Run

```sh
./scripts/build.sh
open "dist/Silent Dictation.app"
```

Wear your AirPods, connect them to the Mac, and select them as sound output. The app enables recording once AirPods motion is streaming or the camera sees your face (no AirPods needed for camera-only use). Allow Motion & Fitness access if macOS asks. The first spoken take also needs microphone access. After granting it, press Space again when you are ready. Spoken takes use the Mac’s default input from Sound settings.

The **Live motion** sidebar shows the last three seconds of rotation rate and user acceleration on the X, Y, and Z axes. The sidebar button in the header toggles it. The plots update whenever motion is streaming, including between takes.

## Collect, train, and evaluate

- Press **Space** to start and **Space** again to stop. **Esc** cancels the current take. Say the phrase once, then mouth the same phrase silently on the next take. The app advances after completing the pair.
- The six phrases are editable. Each starts with five pair slots. Changing a phrase gives that phrase a fresh set of slots and retains the earlier recordings in the archive. Review a completed pair from the sidebar or **Review last pair** and choose **Redo spoken** or **Redo silent**.
- Review the Whistle transcript after each spoken take. The displayed phrase is the label. Silent takes and controls never open the microphone. The four training controls include two idle and two ordinary head-movement takes.
- **Train** fits two motion-only template classifiers. One uses the spoken examples and the other adds their paired silent examples, giving silent examples more weight. Both compare time-normalized motion shapes with banded dynamic time warping and use the recorded controls to filter idle and head motion. The app automatically retrains a current model from existing takes when upgrading from the original classifier.
- **Try it** runs a fresh silent take through the combined model. Weak matches appear as **Best guess**, with a second phrase if it scored closely. **Evaluate** saves a shuffled round with two fresh silent takes per phrase and four controls. Both models score the same trials. Results include phrase accuracy, controls rejected, and confusions. Evaluation and practice recordings stay outside training.

Recordings include the original Core Motion timestamps and rotation rate (rad/s) and user acceleration (g) on all three axes. Spoken captures also store mono 16-bit, 16 kHz WAV files and the host uptime when audio recording started. Phase labels, pair slots, superseded takes, transcripts, sample rates, and evaluation results are in `dataset.json`. Use **Local recordings** to find them. The app resumes incomplete pairs and evaluation rounds after relaunch.

## Local Whistle

The app uses the installed Memo Agent Python runtime and local `whistle.cact` weights through the Cactus Whistle file API. It does not launch Memo Agent or write to its files. The defaults look under `~/dev/memo-agent/state/`. For another local installation, set `SILENT_DICTATION_WHISTLE_PYTHON` and `SILENT_DICTATION_WHISTLE_WEIGHTS` when launching.

```sh
swift test -c release
```

## Camera fork

This fork adds the Mac camera to the AirPods motion signal.

- **Lip features:** Apple Vision face landmarks run on-device and reduce each frame to six mouth and jaw measurements (lip height and width, inner opening and width, jaw drop, roundness). They are divided by the eye distance and measured along the face's own axes, so distance from the camera and head tilt cancel out. They are time-warped and compared with the same DTW template engine as the motion.
- **Fusion:** each sensor scores every phrase on its own. Scores are normalized by that sensor's typical same-phrase distance, then combined with weights from each sensor's leave-one-out accuracy on your training takes. The **Write** result shows what each sensor guessed. **Test** adds a "+ camera" column.
- **Continual calibration:** in **Write**, press Return to accept the result, 1–9 or a chip to correct it, or X for "not a phrase". Each choice becomes a training take, and the model retrains in the background. Each phrase keeps its 6 most recent confirmed takes, so older ones age out as fit, lighting, and posture drift. Confident results where the AirPods and lips agree are learned automatically (toggle in the app).
- **Writing:** recognized phrases are added to a text box with Copy and Clear. Delete removes the last one.
- The vocabulary editor takes 2–30 words or phrases.
- **Transcripts** of spoken takes use the original Whistle runtime if it is installed. Otherwise they use Apple’s built-in on-device speech recognizer (macOS asks for Speech Recognition access once). Recording works either way.
- **Hands-free capture.** With the camera tracking, you do not press anything: the app starts a take when your mouth begins moving and ends it when it stops (toggle in the footer; Space still works). In **Write**, movement that matches no phrase is ignored. Calibration takes start with Space and stop by themselves. **Undo last take** (⌘Z) removes a slip.
- **Takes are trimmed to the mouthed part**, so starting early or stopping late no longer hurts matching. On a real 36-take set this raised leave-one-out lip accuracy from 56% to 83%. `SilentDictation --self-test` prints that number for your own takes.
- The tabs are **Teach**, **Write**, and **Test** (originally Collect, Try it, Evaluate).
- **Guided, silent-only training.** Teach shows one phrase at a time, round by round (every phrase once, then again), with two calibration takes after round 1. Mouth it, Space to start and stop. The model retrains after every take; there is no Train step. Saying each phrase aloud first is an optional research mode (the original paired flow). **Start over** archives all takes.
- **Either sensor works on its own.** Recording starts when the AirPods are streaming *or* the camera sees your face. Camera-only takes train the lip model; AirPods-only takes train the motion model. Takes with both train both, and the two are fused when both are present.
- If there is no camera or permission is off, the app falls back to motion only.

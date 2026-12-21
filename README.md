# Anima Prompt Designer

A Windows desktop prompt-building tool built with PowerShell and WPF, designed specifically for the **Anima** anime text-to-image model and wired to integrate directly with **ComfyUI**. *Coded with Gemini.*

Because Anima works with Danbooru/Gelbooru-style tags, natural language captions, or a mix of both, Prompt Designer gives you a structured interface for assembling, saving, and refining prompts alongside local image generation and optional LLM/tagger tools.

This repository is distributed in a **barebones** state—no third-party binaries, model weights, or tag archives are bundled. On first launch, the app checks for missing dependencies (including Python 3) and offers to install or download them directly from their official upstream sources.

<img width="509" height="285" alt="Screenshot 2026-12-21 061256" src="https://github.com/user-attachments/assets/1552951b-afe1-4422-bc10-fcba9001b965" />

## How It Works

Instead of editing one long wall of text, you assemble a prompt across dedicated sections and save reusable presets for individual pieces (like a character's outfit, a background, or a negative preset) or full prompts. Prompt Designer then combines those pieces into a formatted prompt you can copy, expand with a local LLM, or send straight to ComfyUI.

### Main Tabs

- **Characters** — Define who is in the scene using reusable tag blocks organized by series, character, body, face, hair, and outfit.
- **Composition** — Set up the shot itself, including framing, pose, expression, background, and natural-language description.
- **Meta** — Control quality tags, artist tags, and general meta tags.
- **Negative** — Manage negative prompt tags and reusable negative presets to keep unwanted elements out of generations.
- **Magic Prompt** *(via `MagicBackend\MagicPrompt.ps1`)* — Connect to a local KoboldCPP `.gguf` model to assist with or expand prompts, and run the optional WD EVA02-Large image tagger to pull tags from reference images.
- **Image Generation** *(via `ImageBackend\ImageGen.ps1`)* — Connect to your local ComfyUI server to configure models/LoRAs/VAEs/workflows, generate images directly from the app, and browse saved outputs.

<img width="978" height="653" alt="Screenshot 2026-12-21 061356" src="https://github.com/user-attachments/assets/a8d6cdc2-1105-4424-a7a9-5c4a512f89ec" />

## Key Features

- **Built for Anima** — Structured prompt building geared toward Anima's tag + natural-language workflows (with full Gelbooru tag archive support).
- **ComfyUI Integration** — Connects directly to a local ComfyUI instance via `ImageBackend\ImageGen.ps1`, letting you configure your ComfyUI directory, Python path, model/CLIP/VAE/LoRA files, workflow JSON, output folder, port, and VRAM behavior right from the app.
- **Optional Local AI Helpers** — First-launch setup dialog can download KoboldCPP, the WD EVA02-Large Tagger v3, and the Gelbooru tag database, and install Python 3.12 via `winget` if needed.
- **Portable & Barebones** — No hardcoded user paths, pre-bundled weights, or leftover caches.

## Requirements

- Windows 10 / 11
- Windows PowerShell (built into Windows)
- `curl.exe` (built into Windows 10 / 11)
- **ComfyUI** (optional, installed separately for local image generation with Anima)
- **Python 3** (optional, required only for the WD EVA02 image tagger script `MagicBackend\Tagger\tag_image.py` — checked automatically on launch, with an option to install Python 3.12 via `winget`)

## Getting Started

1. Download the latest release zip from the **Releases** page (or clone this repository) and extract it.
2. Run **`Prompt Designer.exe`**.
3. On launch, the **Optional Components Setup** dialog appears automatically if any dependencies are missing:
   - **KoboldCPP** (`MagicBackend\koboldcpp.exe`) — downloaded from `LostRuins/koboldcpp` latest GitHub release.
   - **WD EVA02-Large Tagger v3** (`MagicBackend\Tagger\model.onnx` and `selected_tags.csv`) — downloaded from `SmilingWolf/wd-eva02-large-tagger-v3` on Hugging Face.
   - **Gelbooru Tag Archive** (`Core\gelbooru_tags.jsonl`) — downloaded from `DraconicDragon/Gelbooru-Tags-Full_2026-06-11` on Hugging Face.
   - **Python 3.12** — if no working Python 3 installation is detected, offers to install it via `winget` (or opens the official Python Windows downloads page if `winget` is unavailable).
4. Click **Download Selected**. Once finished, click **OK** on the restart prompt so Prompt Designer can relaunch and initialize the new dependencies.

You can check **Don't ask again on launch** to skip the startup dialog, and reopen it anytime using the **Setup / Downloads...** button in the bottom-right corner of the main window.

## Image Generation (ComfyUI + Anima)

Anima is an open 2B anime and non-photorealistic text-to-image model by CircleStone Labs in partnership with Comfy Org, supported natively in ComfyUI.

All ComfyUI settings in `Core\imagegen_config.json` start blank by default (with port `8188`) and can be configured inside the app:
- ComfyUI directory & Python executable
- Output directory & gallery sort/thumbnail size
- Diffusion model, CLIP/text encoder, VAE, and LoRA files
- Workflow JSON path, extra launch arguments, and auto-free VRAM toggle

## Local LLM Models (.gguf)

LLM model files are not downloaded automatically. Place any `.gguf` models inside:

```text
MagicBackend\Models\
```

You can also click **Open Models Location** next to **Refresh** inside the app to jump straight to that folder.

## Project Structure

```text
AnimaPromptDesigner/
├── Prompt Designer.exe          # Application launcher
├── Core/
│   ├── PromptDesigner.ps1       # Main WPF interface and setup dialog
│   ├── config.json              # App settings (defaults reset on clean clone)
│   ├── imagegen_config.json     # ComfyUI integration settings
│   ├── app.ico
│   └── splash.png
├── ImageBackend/
│   └── ImageGen.ps1             # ComfyUI integration backend
├── MagicBackend/
│   ├── MagicPrompt.ps1          # KoboldCPP / tagging integration
│   ├── Models/                  # Drop local .gguf models here (auto-created)
│   └── Tagger/
│       └── tag_image.py         # WD EVA02 image tagger helper
└── Saves/
    └── Prompts/
        └── sample_tifa_aerith.json
```

Missing runtime folders (`MagicBackend\Models`, `Saves\Outputs`, etc.) are created automatically as needed.

## Development

This project was coded with **Gemini**.

## Third-Party Components

All optional downloads and external models are fetched directly from their upstream hosts and remain subject to their respective licenses and terms:

- **Anima (CircleStone Labs / Comfy Org)**: https://huggingface.co/circlestone-labs/Anima
- **KoboldCPP**: https://github.com/LostRuins/koboldcpp
- **WD EVA02-Large Tagger v3**: https://huggingface.co/SmilingWolf/wd-eva02-large-tagger-v3
- **Gelbooru Tags Dataset**: https://huggingface.co/datasets/DraconicDragon/Gelbooru-Tags-Full_2026-06-11
- **Python**: https://www.python.org/downloads/windows/

let
  # Shared with Open WebUI for RAG embeddings; keep this in the model set so
  # there is one source of truth for the Ollama-hosted embedding model.
  embedding = "qwen3-embedding:0.6b-q8_0";

  # Small enough to keep available on nearly every Ollama host.
  baseline = [
    # General-purpose multimodal model.
    "qwen3.5:9b-q4_K_M"

    # Lightweight helper for coding, classification, and agents.
    "qwen3.5:4b-q4_K_M"

    # Multilingual and code-aware embedding model.
    embedding

    # DeepSeek-R1-0528-Qwen3-8B.
    #
    # Unlike the 14B and 32B variants, this one received the R1-0528
    # refresh and is therefore the sensible small DeepSeek baseline.
    "deepseek-r1:8b"
  ];

  workstationExtra = [
    # Models that fit reasonably well on a Tesla P100 with 16 GiB VRAM.
    "gemma4:12b-it-q4_K_M"
    "deepseek-r1:14b-qwen-distill-q4_K_M"

    "hermes3:8b-llama3.1-q4_K_M"
    "dolphin3:8b-llama3.1-q4_K_M"

    # Less refusal-heavy variants.
    "huihui_ai/dolphin3-abliterated:8b-llama3.1-q4_K_M"
    "huihui_ai/gemma-4-abliterated:12b"

    # Qwen3-14B abliterated, Q4_K_M.
    #
    # Must be the mradermacher mirror, not richardyoung/Qwen3-14B-abliterated-GGUF:
    # that repository is gated ("gated": "manual"), so anonymous pulls get a 401
    # whose auth realm points at huggingface.co instead of the hf.co registry
    # host. ollama reports that as
    #   Error: pull model manifest: realm host "huggingface.co" does not match
    #   original host "hf.co"
    # and exits non-zero -- which failed ollama-model-loader.service (one
    # parallel pull job, so any single failure fails the unit) on every switch.
    # mradermacher's mirror is ungated and serves the same Q4_K_M quant.
    "hf.co/mradermacher/Qwen3-14B-abliterated-GGUF:Q4_K_M"

    # Use the newer v2 abliteration rather than the older repository.
    "hf.co/mradermacher/DeepSeek-R1-Distill-Qwen-14B-abliterated-v2-GGUF:Q4_K_M"
  ];

  heavyExtra = [
    # DeepSeek-R1 32B: approximately 20 GB, so partial CPU/RAM offload
    # is required with a 16 GiB P100.
    "deepseek-r1:32b-qwen-distill-q4_K_M"

    # Local successors to deepseek-coder:33b.
    "qwen3-coder:30b-a3b-q4_K_M"
    "qwen3-coder-next:q4_K_M"

    # Current larger general-purpose and coding-capable models.
    "qwen3.6:27b-q4_K_M"
    "qwen3.6:35b-a3b-q4_K_M"
    "mistral-small3.2:24b"

    # Newest Qwen generation, paired with its huihui_ai abliterated mirror at
    # the same quant class.  Provenance at review time: base Qwen3.8 links
    # QwenLM/Qwen3 (27.8k stars); the abliterated mirror has no GitHub repo of
    # its own, so its reputation is the HF GGUF (2.9k likes / 5.3M downloads,
    # HF malware scan clean) and ~559k Ollama pulls.  Qwen4 35B-A3B: HF GGUF
    # 2.4k likes / 5.0M downloads, scan clean, ~52k Ollama pulls.
    "qwen3.8:27b-q4_K_M"
    "huihui_ai/Qwen3.8-abliterated:27b-q4_K_M"
    "qwen4:35b-a3b-q4_K_M"
    "huihui_ai/Qwen4-abliterated:35b-a3b-UD-Q4_K_M"

    # Larger Gemma 4 models.
    "gemma4:26b-a4b-it-q4_K_M"
    "gemma4:31b-it-q4_K_M"

    # These Huihui Qwen 3.6 repositories currently expose Q2_K
    # through their documented Ollama command, not Q4_K_M.
    "hf.co/huihui-ai/Huihui-Qwen3.6-27B-abliterated-MTP-GGUF:Q2_K"
    "hf.co/huihui-ai/Huihui-Qwen3.6-35B-A3B-abliterated-MTP-GGUF:Q2_K"

    # Very large coding model; primarily system-RAM bound on a P100.
    "hf.co/mradermacher/Huihui-Qwen3-Coder-Next-Abliterated-GGUF:Q4_K_M"

    # Offensive-security abliterated 35B. The HF proxy rejects the
    # explicit Q4_K tag for this repository, so use "latest", which
    # currently resolves to the Q4_K single-file quant plus its mmproj
    # projector.
    "hf.co/huihui-ai/Huihui-CyberStrike-OffSec-35B-abliterated-GGUF:latest"
  ];

  # Abliterated DeepSeek-V4-Flash GGUF.
  #
  # The unsloth official V4 repository is sharded and cannot be pulled via
  # ollama's registry, and the previous huihui-ai abliterated V4 repository
  # is now gated, so this non-gated CyberNeurova single-file quant is the
  # active V4 variant.
  deepseekV4CyberNeurova = [
    "hf.co/cyberneurova/CyberNeurova-DeepSeek-V4-Flash-abliterated-GGUF:Q2_K"
  ];
in
{
  inherit baseline embedding;

  workstation = baseline ++ workstationExtra;

  heavy =
    baseline
    ++ workstationExtra
    ++ heavyExtra
    ++ deepseekV4CyberNeurova;
}

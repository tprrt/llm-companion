.. SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
.. SPDX-License-Identifier: CC-BY-SA-4.0

.. image:: https://circleci.com/gh/tprrt/llm-companion.svg?style=svg
    :alt: Circle badge
    :target: https://app.circleci.com/pipelines/github/tprrt/llm-companion

.. image:: https://sonarcloud.io/api/project_badges/measure?project=tprrt_llm-companion&metric=alert_status
    :alt: Quality Gate Status
    :target: https://sonarcloud.io/dashboard?id=tprrt_llm-companion

llm-companion — Podman Kubernetes Pod stack for Fedora Server
=============================================================

Rootless Ollama server for **Fedora Server 41+** and **Debian 13+**, managed via
a single Kubernetes Pod manifest (rendered from ``kube/stack.yml.j2``) deployed by Ansible.
Multi-arch ready: x86-64 (CPU, AMD ROCm or NVIDIA CUDA GPU) and ARM64.

----

Stack architecture
------------------

.. code-block::

   LAN, VPN and internet clients (browser, OpenCode)
     │  https://llm_public_hostname/ (Let's Encrypt), or llm_tls_hostnames
     │  (local CA); port 443, redirected to 8080 by the host firewall, which
     │  drops every other inbound connection, except SSH from private networks
     ▼
   llm-companion Pod: one network namespace, containers talk over localhost

   caddy :8080 (HTTPS only), the only port other hosts reach, through 443
     ├─ /ollama/api/*, /ollama/v1/*   Ollama keys   → host :11435, Ollama's key
     │    /ollama/v1/chat/completions,
     │    with cloud fallbacks                       → litellm :4000
     ├─ /searxng/*                    SearXNG keys  → searxng :8888
     └─ everything else               own login     → open-webui :3000
                                      (through anubis :8923, plain HTTP,
                                      see `Anubis`_)

   open-webui :3000
     ├─ chats, task model, embeddings  → host :11435, Ollama's key
     │  (chats and task model through litellm :4000 with cloud fallbacks)
     ├─ web search                     → searxng :8888
     ├─ document text extraction       → tika :9998
     ├─ document vectors               → pgvector :5432 (PostgreSQL, TLS)
     └─ agent shell, once connected    → host :8000

   litellm :4000, with cloud fallbacks (see `Cloud fallbacks`_)
     ├─ first                          → host :11435, Ollama's key
     └─ when Ollama does not answer    → each cloud model in order

   llm-terminal Pod: its own network namespace
   caddy :8000, published on the host for Open WebUI only
     └─ everything                     → open-terminal :8001, plain HTTP

   llm-ollama Pod: its own network namespace, on this host or on Ollama
   hosts (see `Ollama on other hosts`_)
   caddy :11435, published on the host for the stack only
     └─ requests with Ollama's key     → ollama :11434, plain HTTP

   Every arrow is HTTPS unless marked otherwise (see `TLS between the
   services`_).

- Caddy publishes the only port other hosts reach; the other services are
  reachable only inside the pod
- Open Terminal runs the commands of Open WebUI's agents in its own pod, so
  those commands cannot reach SearXNG, Tika or PostgreSQL. Its port
  (``llm_terminal_port``, 8000) is published on the host, and the firewall
  drops it from other hosts
- Ollama runs in its own pod, ``llm-ollama``, so that it restarts and
  upgrades on its own, on this host or on others. Ollama has no
  authentication: Caddy in that pod accepts only requests with the key in
  ``~/.config/ollama/ollama-backend-key.env``, which Open WebUI and the
  stack's Caddy send. The firewall cannot tell Open WebUI's connections
  from Open Terminal's, which leave the host as the same user, so the key
  is what keeps the agents' commands off Ollama. Its port
  (``llm_ollama_port``, 11435) is published on the host, and the firewall
  drops it from other hosts
- Open WebUI listens on 3000, not 8080, so it does not clash with Caddy
- The host's Ollama and SearXNG keys are in ``~/.config/ollama/api-key.env``
  and ``~/.config/ollama/searxng-api-key.env``; each client listed in
  ``llm_clients`` gets its own (see `Per-client keys`_)
- Open WebUI runs its slim image: half the memory of the full one, but no
  vector store other than pgvector, no built-in document parsers (Tika
  replaces them) and no local speech-to-text
- The Open WebUI admin account (``llm_webui_admin_email``, by default
  ``admin@localhost``) is created on the first start, with the password in
  ``~/.config/ollama/open-webui-admin.env``; change it after the first login.
  Sign-ups are off, so no one else can claim the instance; the admin adds
  other accounts
- Open Terminal is used only once an admin connects it in Open WebUI
  (Admin → Connections), at ``https://host.containers.internal:8000`` with
  the key from ``~/.config/ollama/open-terminal-api-key.env``. A connection
  made earlier to ``http://localhost:8000`` or
  ``http://host.containers.internal:8000`` is moved there when the pod
  starts

.. warning::

   There is no plain HTTP. Until ``llm_public_hostname`` (see
   `Public access`_) or ``llm_tls_hostnames`` (see `Local CA names`_) is set,
   the certificate covers only ``localhost``, so the stack is usable only
   from the host itself or through an SSH tunnel.

TLS between the services
~~~~~~~~~~~~~~~~~~~~~~~~

The services also talk to each other over TLS 1.3 (TLS 1.2 or 1.3 for Open
WebUI: uvicorn has no setting for the minimum version), and every client
checks the certificate:

- Each host that runs the stack or Ollama has its own CA, in
  ``~/.config/ollama/tls/``. Its key stays on the host and in its
  backups. Name
  constraints limit it to ``localhost``, ``host.containers.internal``,
  ``127.0.0.1`` and the host's tunnel address, so it cannot sign for any
  other name, although Open WebUI trusts it next to the system's CAs
- The playbook issues the certificates from it: ``stack.crt`` for Open
  WebUI, SearXNG, Tika and PostgreSQL (``localhost``), ``terminal.crt`` for
  Open Terminal's Caddy and ``ollama.crt`` for Ollama's. Each lasts 397
  days, and the playbook issues it again in its last 30 days;
  ``check-services.sh`` fails from then on
- The stack trusts the CAs in ``~/.config/ollama/tls/trusted-ca.pem``: its
  host's, and those of the Ollama hosts
- PostgreSQL accepts TCP connections only over TLS, and Open WebUI checks
  its name (``sslmode=verify-full``)

Three links stay plain HTTP, on a pod's localhost: Ollama, Anubis and Open
Terminal cannot serve TLS, so Caddy, in the same pod, serves it for them.

----

Directory layout
----------------

.. code-block::

   .
   ├── Dockerfile                    # Multi-stage: cpu, rocm and cuda targets
   │
   ├── kube/                         # Kubernetes Pod manifests and Quadlet units
   │   ├── stack.yml.j2              # PVCs + ConfigMap + Pod; rendered per cpu / rocm / cuda
   │   ├── ollama-container.yml.j2   # The Ollama container, included by ollama.yml.j2
   │   ├── ollama.yml.j2             # Pod of an Ollama host: Ollama and its key check
   │   ├── llm-companion.kube        # Quadlet .kube unit — manages the pod via systemd
   │   └── llm-ollama.kube           # Quadlet .kube unit of an Ollama host
   │
   ├── ansible/                      # Ansible playbook and roles
   │   ├── site.yml                  # Top-level playbook
   │   ├── group_vars/all.yml        # Stack-wide variables
   │   ├── inventory/
   │   │   └── hosts.yml.example     # Example inventory — copy and fill in
   │   └── roles/
   │       ├── common/               # Dirs, linger, subuid/subgid
   │       ├── firewall/             # firewalld (Fedora) or ufw (Debian)
   │       ├── podman/               # Install Podman, SELinux boolean, build image
   │       ├── ollama_link/          # WireGuard tunnel and key to the Ollama hosts
   │       ├── llm_ollama/           # Ollama host: manifest, secrets, service
   │       └── llm_stack/            # Render manifest, secrets, service; backups, health check
   │
   ├── caddy/
   │   ├── Caddyfile                 # The stack's Caddy config, embedded in the rendered manifest
   │   ├── public.caddy              # Its public site, added when llm_public_hostname is set
   │   ├── ollama.caddy              # Caddy in the llm-ollama pod: HTTPS and Ollama's key
   │   └── terminal.caddy            # Caddy in the llm-terminal pod: HTTPS for Open Terminal
   │
   ├── modelfiles/                   # Manual alternatives to scripts/pull-models.sh
   │   ├── Modelfile.flint-40b
   │   ├── Modelfile.qwen3.8-27b
   │   ├── Modelfile.laguna-xs-2.1
   │   ├── Modelfile.gemma4-26b
   │   ├── Modelfile.gemma4-12b
   │   └── Modelfile.mimo-v2.6-9b
   │
   ├── scripts/
   │   ├── vm.sh                     # Manage QEMU/KVM VMs (local or remote)
   │   ├── vm/                       # vm.sh subcommands and the in-VM setup script
   │   ├── setup-host.sh             # Detect hardware, run the playbook, start the service
   │   ├── detect-hardware.sh        # Print the accelerator and ollama_build_target
   │   ├── pull-models.sh            # Hardware-aware model pull + variant creation
   │   ├── generate-api-key.sh       # Create Bearer token for the Caddy proxy
   │   ├── check-services.sh         # Health checks for the stack
   │   ├── backup.sh                 # Back up into a restic repository
   │   ├── restore-drill.sh          # Restore a snapshot into a VM and check it
   │   ├── functional-tests.sh       # On-demand behavioral checks (real inference, search, auth)
   │   ├── render-stack.sh           # Render a pod template by hand for podman kube play
   │   └── bench-models.py           # Measure model speed, memory, tool calls and image input
   │
   ├── tests/
   │   └── test-pull-models.sh       # Model selection per hardware profile (run in CI)
   │
   └── renovate.json                 # Update pull requests for the pinned versions

----

Model catalogue
---------------

Sizes are actual on-disk weight sizes (Q4_K_M unless the tag says
otherwise). CPU gates are the resident
memory measured with Ollama 0.40.18 at each variant's context length (weights
plus KV cache), rounded up; speeds are prompt / generation tokens per second
on a Zen 5 laptop CPU (Ryzen AI 7 350, 8 cores) for a ~1.8K-token code prompt.

To re-measure on your own hardware, e.g. after an Ollama upgrade, run
``scripts/bench-models.py`` against a pulled model; ``--help`` lists the
options.

Licenses differ per model: check each model's page on ollama.com before
commercial use. MiMo-V2.6 is MIT, Flint is Apache 2.0, Laguna XS 2.1 is
OpenMDW-1.1 and LFM3 uses the LFM Open License v1.0. GPU models are not
benchmarked here; their gates are estimates from weight sizes, and their
quality figures come from the publishers.

``pull-models.sh`` auto-detects your architecture, GPU, and available RAM, then
selects the **best fitting model per category** (coding, vision, general, embedding).
Run ``./scripts/pull-models.sh --list`` to preview what would be selected on your hardware.

Coding — agentic tool use, multi-file edits
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

.. list-table::
   :header-rows: 1

   * - Variant created
     - Base model
     - Disk
     - Gate
     - Strength
   * - ``flint-40b-32k``
     - ``flint:40b``
     - ~23 GB
     - GPU ≥ 32 GB VRAM
     - MoE 40B/2.5B-active; agentic coding; SWE-bench Verified 74.2 (publisher)
   * - ``qwen3.8-27b-32k``
     - ``qwen3.8:27b``
     - ~18 GB
     - GPU ≥ 24 GB VRAM
     - Newest Qwen; agentic coding + vision + thinking in a single model
   * - ``laguna-xs-2.1-32k``
     - ``laguna-xs-2.1``
     - ~20 GB
     - NVIDIA CUDA ≥ 24 GB VRAM
     - MoE 33B/3B-active; agentic coding; faster than the dense 27B
   * - ``mimo-v2.6-9b-q8_0-32k``
     - ``mimo-v2.6:9b-q8_0``
     - ~10 GB
     - GPU ≥ 12 GB VRAM
     - MiMo-V2.6 9B at Q8; tools + vision; mid-GPU tier
   * - ``mimo-v2.6-9b-16k``
     - ``mimo-v2.6:9b``
     - ~6.6 GB
     - any CPU, 8 GB RAM
     - Code + agent fine-tune of Qwen3.5-9B; tools + vision; 71 / 6.7 tok/s
   * - ``qwen3.5-4b-16k``
     - ``qwen3.5:4b``
     - ~3.3 GB
     - any CPU, 5 GB RAM
     - Tools + vision; 121 / 11.8 tok/s
   * - ``qwen3.5-0.8b-4k``
     - ``qwen3.5:0.8b``
     - ~1.3 GB
     - any CPU, 2 GB RAM
     - Tools + vision on constrained devices; 484 / 31.7 tok/s

Vision — image / schematic input, multilingual
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

.. list-table::
   :header-rows: 1

   * - Variant created
     - Base model
     - Disk
     - Gate
     - Strength
   * - ``qwen3.8-27b-32k``
     - ``qwen3.8:27b``
     - ~18 GB
     - GPU ≥ 24 GB VRAM
     - Vision alongside coding and general use; one pull covers all three
   * - ``gemma4-26b-16k``
     - ``gemma4:26b``
     - ~18 GB
     - GPU ≥ 20 GB VRAM
     - MoE 25B/3.8B-active; alternative to Qwen3.8 27B, fewer active parameters
   * - ``gemma4-12b-16k``
     - ``gemma4:12b``
     - ~7.7 GB
     - GPU ≥ 12 GB VRAM
     - Native multimodal; mid-GPU tier
   * - ``gemma4-e4b-8k``
     - ``gemma4:e4b``
     - ~6.6 GB
     - any CPU, 8 GB RAM
     - Native multimodal; fastest 8 GB pick; 201 / 16.5 tok/s
   * - ``ministral-3-3b-16k``
     - ``ministral-3:3b``
     - ~3 GB
     - any CPU, 5 GB RAM
     - Vision; 40+ languages; 182 / 14.3 tok/s
   * - ``qwen3.5-0.8b-4k``
     - ``qwen3.5:0.8b``
     - ~1.3 GB
     - any CPU, 2 GB RAM
     - Smallest vision model with tools; 484 / 31.7 tok/s

General — chat, reasoning, quick one-shot questions
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

.. list-table::
   :header-rows: 1

   * - Variant created
     - Base model
     - Disk
     - Gate
     - Strength
   * - ``qwen3.8-27b-32k``
     - ``qwen3.8:27b``
     - ~18 GB
     - GPU ≥ 24 GB VRAM
     - Thinking model; best general pick at the 24 GB tier
   * - ``gemma4-26b-16k``
     - ``gemma4:26b``
     - ~18 GB
     - GPU ≥ 20 GB VRAM
     - MoE 25B/3.8B-active; alternative to Qwen3.8 27B, fewer active parameters (``--all``)
   * - ``gemma4-12b-16k``
     - ``gemma4:12b``
     - ~7.7 GB
     - GPU ≥ 12 GB VRAM
     - General + vision on mid-range GPUs
   * - ``gemma4-e4b-8k``
     - ``gemma4:e4b``
     - ~6.6 GB
     - any CPU, 8 GB RAM
     - Native multimodal; fastest 8 GB pick; 201 / 16.5 tok/s
   * - ``ministral-3-3b-16k``
     - ``ministral-3:3b``
     - ~3 GB
     - any CPU, 5 GB RAM
     - Vision; 40+ languages; 182 / 14.3 tok/s
   * - ``lfm3-1.7b-4k``
     - ``lfm3:1.7b``
     - ~1.1 GB
     - any CPU, 2 GB RAM
     - Hybrid model for local agents; 256K native context; 318 / 30.5 tok/s

Embedding — RAG / document search (Open WebUI)
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

.. list-table::
   :header-rows: 1

   * - Variant created
     - Base model
     - Disk
     - Gate
     - Strength
   * - ``embeddinggemma-300m-2k``
     - ``embeddinggemma:300m``
     - ~620 MB
     - any CPU, 1 GB RAM
     - Open WebUI document upload and semantic search; 3,040 tok/s

.. note::

   ``embeddinggemma:300m`` is not a chat model — it converts text to vectors
   for Open WebUI's RAG feature (document upload + semantic search). It is
   pulled on any hardware and set as ``RAG_EMBEDDING_MODEL`` in the stack
   manifests. Its 2K context fits Open
   WebUI's default ~1,000-character chunks. Changing the embedding model
   means re-indexing documents already in Open WebUI; so does upgrading
   from a version that stored them in Chroma, before the switch to pgvector.

.. note::

   **Task model:** ``qwen3.5-0.8b-4k`` (``qwen3.5:0.8b``) is always created, on
   every hardware tier, regardless of which model wins the categories above.
   Open WebUI uses it as ``TASK_MODEL`` for background jobs (chat titles, tags,
   web search queries) so those requests don't evict the main chat model from
   memory, with thinking disabled through ``TASK_MODEL_PARAMS``. Each task
   takes about 2 s on the CPU above.

.. note::

   **Tool calls:** every CPU model above returns real tool calls. The
   Qwen2.5-Coder models previously listed wrote them as plain JSON text, which
   Ollama does not turn into ``tool_calls``, so OpenCode and other agents
   never saw them.

.. note::

   **Gemma 4 "effective" parameters:** ``gemma4:e4b``'s "4B" refers to
   *effective* (active) parameters, not on-disk weight size — the actual
   Q4_K_M download is 6.6 GB, larger than some models with bigger parameter
   counts in their name. Its hardware gate (8 GB RAM) reflects the measured
   memory use.

.. note::

   **Thinking:** the Qwen3.5, MiMo and LFM3 models think by default, and on
   Ollama 0.40.x they ignore a ``/no_think`` system prompt. On a CPU host this
   can take longer than the answer itself. Disable it per request: Ollama's
   ``"think": false``, or ``"reasoning_effort": "none"`` on the
   OpenAI-compatible ``/ollama/v1`` endpoint. On CPU hosts, Open WebUI chats
   default to no thinking (``llm_chat_thinking``, on by default with a GPU);
   the per-chat toggle and per-model settings override it.

Switch models inside OpenCode at any time with ``/models``.

Cloud fallbacks
~~~~~~~~~~~~~~~

When Ollama does not answer (stopped, host down, tunnel cut), chats can go
to cloud models instead, with no change on the client: Open WebUI's chats
and the chats on ``/ollama/v1`` (OpenCode) go through LiteLLM, in the
stack's pod, which tries Ollama first, then each model of
``llm_fallback_providers`` in order, and goes back to Ollama once it
answers. Off by default: with the list empty, nothing leaves the host.

.. code-block:: yaml

   # ansible/inventory/hosts.yml, per host, or group_vars/all.yml
   llm_fallback_providers:
     - {provider: lumo, model: openai/lumo-max, api_base: "https://lumo-api.proton.me/v1"}
     - {provider: openrouter, model: "openrouter/~deepseek/deepseek-flash-latest"}
     - {provider: anthropic, model: anthropic/claude-opus-5-5}
     - {provider: anthropic, model: anthropic/claude-sonnet-5-5}

Each provider's key goes in ``~/.config/ollama/fallback-keys.env`` on the
host, as ``LUMO_API_KEY=``, ``OPENROUTER_API_KEY=`` and
``ANTHROPIC_API_KEY=`` lines. The playbook sets the file to mode 0600,
and stops if a listed provider has no key.

.. list-table::
   :header-rows: 1

   * - Provider
     - Model
     - Tested
   * - Lumo (Proton)
     - ``lumo-max``, OpenAI-compatible API
     - No. It gets Open WebUI's ``"reasoning_effort": "none"`` as is;
       whether it accepts that value is not known
   * - OpenRouter
     - ``~deepseek/deepseek-flash-latest``
     - Yes: chats switch in about 5 s when Ollama stops, and back
   * - Anthropic
     - ``claude-opus-5-5``, ``claude-sonnet-5-5``
     - No

- The cloud models answer only as fallbacks: they are not in the model
  lists, and a request that names one, or that carries its own
  ``fallbacks``, is refused. A request Ollama refuses, e.g. with a broken
  image, gets Ollama's error and does not go to the cloud. A slow answer
  from Ollama is not a failure: LiteLLM waits up to
  ``llm_fallback_timeout`` (600 s) for it.
- Before each chat, LiteLLM checks which Ollama URLs answer within 3 s, and
  sends the chat to one of those that have the model: with several Ollama
  hosts, one that is down is left out. Before a chat goes to the cloud, the
  URLs that did not answer are checked again, for up to 10 s, so a slow
  check alone does not send chats to the cloud; when a host is unreachable
  rather than refusing connections, the chat that finds it down waits about
  13 s for the cloud's answer. A URL that fails a check is left out for
  10 s, so once Ollama is back, chats can still go to the cloud for up to
  10 s. A reply already streaming when Ollama stops ends with an error; the
  next request goes to the cloud.
- An Ollama URL that refuses LiteLLM's check, with a wrong key (HTTP 4xx)
  or a certificate LiteLLM does not accept, does not count as down: chats
  get HTTP 502 naming the URL and the reason, not a cloud answer.
- Model names work with or without ``:latest``, as with Ollama.
- A model pulled at any time answers at once. Open WebUI lists the models
  LiteLLM found when it started; the playbook restarts both, if they run,
  when a pull changed Ollama's models. After pulling one by hand, list it
  with:

  .. code-block:: bash

     podman restart llm-companion-litellm &&
       podman wait --condition=healthy llm-companion-litellm &&
       podman restart llm-companion-open-webui
- A model name LiteLLM has not seen on any Ollama URL gets HTTP 404, also
  while Ollama is down: it does not go to the cloud.
- With fallbacks on, Open WebUI reaches its models through an OpenAI
  connection to LiteLLM, added to the OpenAI connections an admin made,
  and its Ollama connection is off: manage Ollama's models with
  ``pull-models.sh``, not from Open WebUI's admin page. Turning fallbacks
  off gives the chats back to the Ollama connection.
- When the stack starts, Open WebUI waits up to 2 min for LiteLLM. If
  LiteLLM is not up by then, restart Open WebUI once it is.
- Ollama's own API (``/ollama/api``) and the rest of ``/ollama/v1``, such
  as embeddings, do not fall back.
- LiteLLM uses about 900 MB of memory.

----

Setup
-----

Deploy in a QEMU/KVM VM
~~~~~~~~~~~~~~~~~~~~~~~

``vm.sh`` provisions a QEMU/KVM VM that runs the full stack — same Ansible playbook,
same ``kube/stack.yml.j2``, same build process. Use it for local testing or to deploy the
VM on a remote server.

Host prerequisites
^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   sudo dnf install qemu-kvm qemu-img wget curl genisoimage

Ensure your user can use KVM:

.. code-block:: bash

   sudo usermod -aG kvm $USER && newgrp kvm   # or log out/in

Workflow
^^^^^^^^

``build`` is the one-time provisioning step; ``start``/``stop`` are for day-to-day
operation. Each built VM is identified by a ``--name`` (defaults to the distro name
when omitted) and stores its settings in ``<vm-dir>/<name>.conf``.

.. code-block:: bash

   # First build — name defaults to 'fedora'
   ./scripts/vm.sh build
   # Or with an explicit name (e.g. to run multiple VMs with different resources)
   ./scripts/vm.sh build --distro fedora --name fedora-gpu --ram 32 --cpus 8

   # Subsequent boots (~2 min from the pre-built golden image)
   # --name is auto-detected when only one .conf exists in vm-dir
   ./scripts/vm.sh start
   ./scripts/vm.sh stop

After a code change, rebuild the golden image:

.. code-block:: bash

   ./scripts/vm.sh clean && ./scripts/vm.sh build && ./scripts/vm.sh start

   # Explicit name when multiple VMs exist
   ./scripts/vm.sh clean --name fedora-gpu && \
   ./scripts/vm.sh build --name fedora-gpu --distro fedora --ram 32 --cpus 8 && \
   ./scripts/vm.sh start --name fedora-gpu

Build-only options (``--distro``, ``--ram``, ``--cpus``, ``--disk``, ``--ssh-port``,
``--web-port``, ``--wg-port``, ``--image``) are only valid for ``build``; other subcommands load
those settings from ``<name>.conf``.

Systemd user service
^^^^^^^^^^^^^^^^^^^^

.. code-block:: ini

   [Service]
   Type=notify
   NotifyAccess=all
   ExecStart=/path/to/vm.sh start --name <name>
   ExecStop=/path/to/vm.sh stop  --name <name>

When started as a service, ``vm.sh start`` signals readiness once the VM is up
then stays alive forwarding ``journalctl --user -f`` output from inside the VM
to stdout, which systemd captures to journald. Interactive runs exit after
printing the ready banner (QEMU keeps running in the background).

``build`` writes the unit file (using the same RAM/CPU settings as the build)
but does not activate it. Run ``enable`` once to register the service:

.. code-block:: bash

   ./scripts/vm.sh enable              # auto-detected when only one VM exists
   ./scripts/vm.sh enable --name fedora-gpu
   ./scripts/vm.sh disable --name fedora-gpu   # stop + disable (unit file is kept)

   # Day-to-day (service name matches --name)
   systemctl --user start   llm-companion-vm-fedora-gpu.service
   systemctl --user stop    llm-companion-vm-fedora-gpu.service
   journalctl --user -u     llm-companion-vm-fedora-gpu.service -f

``enable`` activates ``loginctl linger`` so the user's systemd instance —
and this service — start at boot without an active login session.

Connection info
^^^^^^^^^^^^^^^

.. list-table::
   :header-rows: 1

   * - Service
     - URL / command
   * - Open WebUI
     - ``https://localhost:8080``
   * - Ollama API
     - ``https://localhost:8080/ollama/v1``  (Bearer token printed at the end)
   * - SearXNG
     - ``https://localhost:8080/searxng/``
   * - SSH
     - ``ssh -p 2222 fedora@127.0.0.1``

Accessing services from a remote server
^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^

When the VM runs on a remote server (e.g. reachable only over VPN), open an
SSH local-port-forward to the VM's web port (8080 on the server, forwarded
to the VM's port 443):

.. code-block:: bash

   ssh -N -L 8080:localhost:8080 user@server   # keep terminal open
   # or in the background:
   ssh -fN -L 8080:localhost:8080 user@server

All services are then reachable on your local machine:

.. list-table::
   :header-rows: 1

   * - Service
     - URL
   * - Open WebUI
     - ``https://localhost:8080``
   * - Ollama API
     - ``https://localhost:8080/ollama/v1``
   * - SearXNG
     - ``https://localhost:8080/searxng/``

For convenience, add the forwards to ``~/.ssh/config`` so any ``ssh
llm-server`` session opens the tunnels automatically:

.. code-block:: text

   Host llm-server
       HostName server.example.com
       User     myuser
       LocalForward 8080 localhost:8080
       LocalForward 2222 localhost:2222   # optional: reach the VM console locally

The second ``LocalForward`` lets you run ``./scripts/vm.sh console`` or
``ssh -p 2222 fedora@127.0.0.1`` from your local machine as if the VM were
local.

Pull models inside the VM
^^^^^^^^^^^^^^^^^^^^^^^^^

SSH into the VM and run the pull script directly:

.. code-block:: bash

   ./scripts/vm.sh console
   pull-models.sh

Tear down
^^^^^^^^^

.. code-block:: bash

   ./scripts/vm.sh stop                  # auto-detected when one VM
   ./scripts/vm.sh stop --name fedora-gpu
   ./scripts/vm.sh clean                 # stop + delete overlay/golden (keeps base image)
   ./scripts/vm.sh clean --name fedora-gpu
   ./scripts/vm.sh mrproper              # also delete the downloaded base image

Build options
^^^^^^^^^^^^^

These options are only valid for ``build``. Other subcommands read the values from
``<name>.conf``.

.. code-block:: bash

   ./scripts/vm.sh build --distro fedora        # fedora (default) or debian
   ./scripts/vm.sh build --name fedora-gpu      # VM name (default: distro name)
   ./scripts/vm.sh build --ram 12               # 12 GB RAM  (unit: GB, no upper limit)
   ./scripts/vm.sh build --cpus 8               # 8 vCPUs
   ./scripts/vm.sh build --disk 60              # 60 GB overlay disk
   ./scripts/vm.sh build --ssh-port 2222        # host SSH port  (default: 2222)
   ./scripts/vm.sh build --web-port 8080        # host web port  (default: 8080)
   ./scripts/vm.sh build --wg-port 51820        # host UDP port to the VM's WireGuard (default: none)
   ./scripts/vm.sh build --image /path/to/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2

A downloaded image is checked before use: Fedora's against its signed
CHECKSUM file, with the keys from fedoraproject.org; Debian's against
``SHA512SUMS``, which Debian does not sign. An image given with ``--image``
is not checked.

Remote server:

.. code-block:: bash

   ./scripts/vm.sh build --host myserver.example.com  # rsync + build on remote host
   ./scripts/vm.sh start --host myserver.example.com  # forward any subcommand

x86-64 (CPU only)
~~~~~~~~~~~~~~~~~~

Clone and configure inventory
^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   git clone https://github.com/tprrt/llm-companion
   cd llm-companion

   # Copy the example inventory and fill in your server's details:
   cp ansible/inventory/hosts.yml.example ansible/inventory/hosts.yml
   $EDITOR ansible/inventory/hosts.yml

Minimum inventory entry:

.. code-block:: yaml

   all:
     children:
       llm_companion:
         hosts:
           my-server:
             ansible_host: 192.168.1.100
             ansible_user: fedora
             ansible_ssh_private_key_file: ~/.ssh/id_ed25519

Run the Ansible playbook
^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml

The playbook handles everything in order:

- **common**: creates required directories, enables ``loginctl linger``, sets up subuid/subgid
- **firewall**: drops every inbound connection except port 443, redirected
  to Caddy's 8080 and open to every source or only to
  ``llm_allowed_networks``, and SSH from
  ``llm_ssh_allowed_networks``, and outbound ones except DNS, HTTP(S), NTP,
  DHCP and ``llm_egress_ports`` (firewalld on Fedora, in its own
  ``llm-companion`` default zone; ufw on Debian)
- **podman**: installs Podman + buildah, sets SELinux boolean, builds the Ollama image
- **ollama_link**: the WireGuard tunnel, only with Ollama hosts, see
  `Ollama on other hosts`_
- **llm_ollama**: renders ``kube/ollama.yml.j2``, Ollama's pod, and its
  secrets, installs and enables its service
- **llm_stack**: renders ``kube/stack.yml.j2`` for the host's GPU, generates API key and secrets, installs and enables the service

To accept connections only from your LAN or VPN, list the networks in
``ansible/group_vars/all.yml`` or in the host's inventory entry:

.. code-block:: yaml

   llm_allowed_networks: ["192.168.1.0/24", "100.64.0.0/10"]

Networks removed from the list later have their rules removed on the next
playbook run; an empty list opens the port to every source again.

SSH is accepted only from private, CGNAT and IPv6 unique and link-local
networks (``llm_ssh_allowed_networks``). The playbook stops before applying
a list that would drop its own SSH connection.

Outbound connections, from the host and the containers alike, are refused
except DNS, HTTP, HTTPS, NTP, DHCP and ICMP. List the other ports the host
needs, such as git over SSH, NFS, or a VPN the host dials out to
(WireGuard, Tailscale); without the VPN's port, the VPN breaks at the next
reboot, and SSH over it with it:

.. code-block:: yaml

   llm_egress_ports: ["22/tcp", "2049/tcp", "51820/udp"]

Each source address (each /56 for IPv6) may keep ``llm_web_conn_limit``
connections (64) open to port 443 and open ``llm_web_rate_limit`` (120)
new ones a minute, and 10 new SSH connections a minute; further connection
attempts are dropped. The ``llm-companion-limits`` service loads these
rules as an nftables table next to firewalld or ufw. They slow down
scrapers and floods from a few sources. There is no limit across all
sources, which spoofed SYNs could exhaust to shut every client out; a
flood from many sources, or one that fills the uplink, has to be stopped
upstream, by the provider or a filtering proxy.

Accepted risks
^^^^^^^^^^^^^^

- Open Terminal runs the commands Open WebUI's agents send it. A prompt
  injection, e.g. from a web page a search returned, or a stolen Open WebUI
  account can run code as the host user in that container. Its own pod keeps
  it off the other services, and the firewall keeps its port off the network,
  but it can reach the internet through the allowed outbound ports. Leave it
  unconnected in Open WebUI if no agent needs a shell.
- The stack does not encrypt the disk, detect intrusions or ship logs to
  another host. Set those up on the host if it needs them: the volumes hold
  every chat and document in clear.
- ``pull-models.sh`` pulls Ollama models by tag, which the publisher can
  move to other weights.
- With cloud fallbacks, a chat sent while Ollama does not answer goes to a
  cloud provider with its whole history, including document excerpts and
  web search results added to it, and so do the title and tag requests
  Open WebUI makes from it.

Public access
^^^^^^^^^^^^^

Clients reach the stack over HTTPS on port 443, which the firewall redirects
to Caddy's port 8080; other hosts cannot connect to 8080 directly. Plain
HTTP gets an HTTP 400 reply. The key exchange is the hybrid post-quantum
X25519MLKEM768, or X25519 for clients whose TLS library has no ML-KEM
(e.g. OpenSSL before 3.5).

Point a public DNS name to the host, or to the router forwarding TCP port
443 to it, and set:

.. code-block:: yaml

   llm_public_hostname: "llm.example.org"

Caddy gets a Let's Encrypt certificate for that name through the TLS-ALPN
challenge, which arrives on port 443; port 80 stays closed. LAN, VPN and
internet clients all use ``https://llm.example.org/``: on the LAN, the name
must resolve to the host's LAN address (local DNS) or the router must loop
connections to its public address back (NAT loopback).
``llm_allowed_networks`` must stay empty: Let's Encrypt validates the name
from addresses no list can name, so the playbook refuses the combination.

Keep Anubis on, and give each API client its own key (see
`Per-client keys`_), so that a leaked key can be revoked alone.

Local CA names
^^^^^^^^^^^^^^

Without a public DNS name, list the names and addresses clients use:

.. code-block:: yaml

   llm_tls_hostnames: ["llm.lan", "192.168.1.100"]

Caddy serves them with certificates from its own local CA, kept in the
``llm-caddy-data`` volume. Clients connecting through any other name get a
TLS error. Export the CA certificate once the service is up, and make each
client trust it:

.. code-block:: bash

   podman cp llm-companion-caddy:/data/caddy/pki/authorities/local/root.crt llm-companion-ca.crt

   # Fedora client
   sudo cp llm-companion-ca.crt /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust
   # Debian client
   sudo cp llm-companion-ca.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates
   # OpenCode (Node.js does not read the system store)
   export NODE_EXTRA_CA_CERTS=/path/to/llm-companion-ca.crt

Browsers may need the certificate imported into their own store. Then use
e.g. ``"baseURL": "https://llm.lan/ollama/v1"`` in ``opencode.json``. Both
variables can be set together, with different names.

Anubis
^^^^^^

`Anubis <https://anubis.techaro.lol/>`_ keeps crawlers off Open WebUI:
browsers solve a short proof-of-work challenge before the Open WebUI login,
again after 7 days or when the pod restarts. Known AI crawlers are refused;
clients that do not claim to be a browser, such as curl, pass unchallenged.
The ``/ollama/`` and ``/searxng/`` routes skip Anubis and keep their Bearer
keys.

After a challenge, Anubis only redirects back to ``llm_public_hostname``,
``llm_tls_hostnames`` and ``localhost`` on any port.

To leave Anubis out:

.. code-block:: yaml

   llm_anubis: false

Or use the hardware-aware setup script
^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^

``scripts/setup-host.sh`` detects the target's CPU/RAM/accelerator (cpu / AMD
ROCm / NVIDIA CUDA), writes the matching ``ollama_build_target`` to
``ansible/inventory/host_vars/<hostname>.yml``, runs the playbook above, and
starts the service — one command instead of three:

.. code-block:: bash

   ./scripts/setup-host.sh my-server   # hostname must match an entry in hosts.yml

For local self-provisioning (no inventory needed):

.. code-block:: bash

   ./scripts/setup-host.sh

Pull models
^^^^^^^^^^^

.. code-block:: bash

   ./scripts/pull-models.sh               # best model per category (coding, vision, general, embedding)
   ./scripts/pull-models.sh --list        # dry run — show what would be pulled
   ./scripts/pull-models.sh --all         # pull all models that fit the hardware
   ./scripts/pull-models.sh --reserve 4   # reserve 4 GB instead of the default 2 GB

``pull-models.sh`` auto-detects your architecture (x86_64 / aarch64), GPU (AMD ROCm
/ NVIDIA CUDA), and available RAM, then selects the **best fitting model per category**.
Hardware gate is based on total RAM minus a configurable reserve (default: 2 GB).
To override detection, e.g. to pick CPU models on a GPU host or preview
another machine, set ``LLM_ACCEL`` (cpu, rocm, cuda), ``LLM_VRAM_GB`` and
``LLM_RAM_GB``: ``LLM_ACCEL=cuda LLM_VRAM_GB=24 ./scripts/pull-models.sh --list``.

On an 8 GB CPU host (2 GB reserved, 6 GB effective), selects:
``qwen3.5-4b-16k`` (coding), ``ministral-3-3b-16k`` (vision and general),
``qwen3.5-0.8b-4k`` (task model, always pulled) and ``embeddinggemma-300m-2k``
(embedding). From 10 GB of RAM (8 GB effective), ``mimo-v2.6-9b-16k`` takes
coding and ``gemma4-e4b-8k`` takes vision and general.

Verify the proxy
^^^^^^^^^^^^^^^^

.. code-block:: bash

   # Read your key
   KEY=$(grep OLLAMA_API_KEY ~/.config/ollama/api-key.env | cut -d= -f2-)

   # Should return model list JSON
   curl -sk -H "Authorization: Bearer $KEY" https://localhost:8080/ollama/api/tags | python3 -m json.tool

   # Should return 401
   curl -sk https://localhost:8080/ollama/api/tags

   # Open WebUI (no auth at proxy level — Open WebUI has its own login)
   curl -sk -o /dev/null -w "%{http_code}" https://localhost:8080/
   # Expected: 200

   # SearXNG (its own Bearer token)
   SKEY=$(grep SEARXNG_API_KEY ~/.config/ollama/searxng-api-key.env | cut -d= -f2-)
   curl -sk -H "Authorization: Bearer $SKEY" \
       'https://localhost:8080/searxng/search?q=test&format=json' | python3 -m json.tool

Functional tests
^^^^^^^^^^^^^^^^

The commands above are a useful one-off manual check. For a repeatable,
scriptable version — real inference through Ollama, a real SearXNG search,
Caddy auth enforcement, and Open WebUI's connectivity to Ollama — run:

.. code-block:: bash

   ./scripts/functional-tests.sh                         # on the deployed host
   ssh myhost 'bash -s' < scripts/functional-tests.sh    # bare-metal host, no repo checked out
   ./scripts/vm.sh functional-check                      # against a running VM

With cloud fallbacks, it also checks a chat through LiteLLM;
``--fallback-switch`` stops Ollama for one chat, which a cloud model must
answer, then starts it again (that prompt goes to the provider):

.. code-block:: bash

   ssh myhost 'bash -s -- --fallback-switch' < scripts/functional-tests.sh

Requires a pulled model (``./scripts/pull-models.sh``) and the same
``OLLAMA_API_KEY`` as ``check-services.sh``. Not installed by Ansible and not
run in CI — it needs a live deployment with pulled models and network
access, so it is meant to be run on demand, not as routine monitoring.

Configure OpenCode
^^^^^^^^^^^^^^^^^^

``~/.config/opencode/opencode.json`` on the **client**:

.. code-block:: json

   {
     "$schema": "https://opencode.ai/config.json",
     "model": "ollama/mimo-v2.6-9b-16k",
     "provider": {
       "ollama": {
         "npm": "@ai-sdk/openai-compatible",
         "name": "Ollama",
         "options": {
           "baseURL": "https://<host>/ollama/v1",
           "headers": {
             "Authorization": "Bearer sk-ollama-<your-key>"
           }
         },
         "models": {
           "mimo-v2.6-9b-16k": { "name": "MiMo-V2.6 9B — coding (16k)",       "tools": true },
           "qwen3.5-4b-16k":   { "name": "Qwen3.5 4B — coding (16k)",         "tools": true },
           "gemma4-e4b-8k":    { "name": "Gemma 4 4B — vision/general (8k)",  "tools": true }
         }
       }
     }
   }

Replace ``<host>`` with ``llm_public_hostname`` or one of
``llm_tls_hostnames``.

With cloud fallbacks (see `Cloud fallbacks`_), OpenCode falls back
through the same ``ollama`` provider, with no change here.

AMD Radeon GPU (x86-64)
~~~~~~~~~~~~~~~~~~~~~~~~

Additional prerequisites
^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   sudo usermod -aG render,video $USER   # logout/login required after

   sudo dnf install rocm-hip rocm-opencl rocm-smi
   rocm-smi --showproductname
   rocminfo | grep gfx   # note your gfx version

Run the Ansible playbook
^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml \
       -e "ollama_build_target=rocm"

This builds ``localhost/ollama-rocm:latest``, writes a CDI spec
(``/etc/cdi/amd.yaml``) for ``/dev/kfd`` and the ``/dev/dri`` nodes, and
deploys the ROCm variant of the stack manifest, which requests them with
``resources.limits."amd.com/gpu=all": 1`` and keeps your ``render`` and
``video`` groups in the pod. On Fedora it also turns on the SELinux boolean
``container_use_devices``. Re-run the playbook after adding a GPU.

If your card needs ``HSA_OVERRIDE_GFX_VERSION``, set
``ollama_hsa_override_gfx_version`` (e.g. ``"11.0.0"``) in
``ansible/group_vars/all.yml`` or the host's inventory entry, then re-run the
playbook.

Pull GPU models
^^^^^^^^^^^^^^^

.. code-block:: bash

   ./scripts/pull-models.sh         # best fitting model per category
   ./scripts/pull-models.sh --all   # every model that fits the VRAM

Models available by VRAM: from 12 GB ``mimo-v2.6-9b-q8_0-32k`` (coding) and
``gemma4-12b-16k`` (vision/general); from 20 GB ``gemma4-26b-16k``; from
24 GB ``qwen3.8-27b-32k``; from 32 GB ``flint-40b-32k`` (coding). The default
run pulls the best of these per category; ``--all`` pulls every one that fits.

Add the ones you pulled to the ``opencode.json`` models block:

.. code-block:: json

   "mimo-v2.6-9b-q8_0-32k": { "name": "MiMo-V2.6 9B Q8 — coding (32k)",       "tools": true },
   "gemma4-12b-16k":        { "name": "Gemma 4 12B — vision/general (16k)",   "tools": true },
   "gemma4-26b-16k":        { "name": "Gemma 4 26B — vision/general (16k)",   "tools": true },
   "qwen3.8-27b-32k":       { "name": "Qwen3.8 27B — agentic (32k)",          "tools": true },
   "flint-40b-32k":         { "name": "Flint 40B — agentic coding (32k)",     "tools": true }

Change default to the best coding model pulled, e.g.
``"model": "ollama/qwen3.8-27b-32k"``.

NVIDIA GPU (x86-64)
~~~~~~~~~~~~~~~~~~~

Additional prerequisites
^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   nvidia-smi   # confirm the driver is installed and the GPU is visible

The NVIDIA Container Toolkit and its generated CDI spec are installed
automatically by the Ansible ``podman`` role when ``ollama_build_target:
cuda`` — no manual toolkit setup needed, only the driver itself.

Run the Ansible playbook
^^^^^^^^^^^^^^^^^^^^^^^^

.. code-block:: bash

   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml \
       -e "ollama_build_target=cuda"

Or let ``scripts/setup-host.sh`` detect it automatically (see "Setup" above).

This builds ``localhost/ollama-cuda:latest``, installs the NVIDIA Container
Toolkit, generates a CDI spec, and deploys the CUDA variant of the stack
manifest, which requests the GPU via
``resources.limits."nvidia.com/gpu=all": 1``.

As with ROCm, CDI grants access to the GPU devices only, not the whole host.

Pull GPU models
^^^^^^^^^^^^^^^

.. code-block:: bash

   ./scripts/pull-models.sh         # best fitting model per category
   ./scripts/pull-models.sh --all   # every model that fits the VRAM

Same GPU tiers as the ROCm path (see that section for the ``opencode.json``
entries), plus ``laguna-xs-2.1-32k`` (coding, CUDA only) from 24 GB.

ARM64
~~~~~

No code changes needed — the same Dockerfile ``cpu`` target, ``kube/stack.yml.j2``,
Ansible playbook, and scripts work unchanged on ARM64.

.. code-block:: bash

   # Run the playbook targeting your ARM64 host:
   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml

   # Cross-build from x86-64 (if needed):
   sudo dnf install qemu-user-static
   podman build --platform linux/arm64 --target cpu -t ollama-cpu:arm64 .

Then pull models with RAM auto-detection:

.. code-block:: bash

   ./scripts/pull-models.sh

On a 4 GB device (2 GB effective after the default 2 GB reserve),
``pull-models.sh`` pulls ``qwen3.5:0.8b`` (coding, vision and task model),
``lfm3:1.7b`` (general) and ``embeddinggemma:300m``; ``ministral-3:3b`` needs 5 GB
effective.
Models above the hardware gate are automatically skipped.

Ollama on other hosts
~~~~~~~~~~~~~~~~~~~~~

Ollama can run on other hosts, such as GPU servers, while one host runs the
rest of the stack. List them in the ``llm_ollama`` inventory group, and give
every host of both kinds an IPv4 address in the WireGuard tunnel:

.. code-block:: yaml

   all:
     children:
       llm_companion:
         hosts:
           front:
             ansible_host: 192.168.1.100
             llm_wg_address: 10.77.0.1
       llm_ollama:
         hosts:
           gpu1:
             ansible_host: 192.168.1.101
             ollama_build_target: cuda
             llm_wg_address: 10.77.0.2
             llm_ollama_models: ["qwen3.8:27b", "flint:40b"]
           gpu2:
             ansible_host: 192.168.1.102
             ollama_build_target: rocm
             llm_wg_address: 10.77.0.3
             llm_ollama_models: ["qwen3.8:27b"]

Run the playbook on all of them the first time: each host reads its peers'
WireGuard public keys over SSH, and the Ollama hosts read the key of the
hosts that use them. Later runs may use ``--limit``.

- An Ollama host runs only the ``llm-ollama`` service, which accepts the
  key of each host that runs the stack. Its firewall accepts WireGuard on
  ``llm_wg_port`` (51820/udp) from ``llm_wg_allowed_networks`` (every
  source when empty), and ``llm_ollama_port`` (11435/tcp) only through the
  tunnel, from the other hosts' tunnel addresses; it has no web port.
- The other hosts dial each Ollama host at ``llm_wg_endpoint``
  (``ansible_host:51820`` by default) and run no Ollama of their own.
  Open WebUI lists the models of every Ollama host and sends each request
  to one that has the model, picked at random; its embeddings go to the
  first Ollama host.
- Caddy's ``/ollama/`` route sends each API request to the Ollama host with
  the fewest requests in progress, and leaves out a host that fails its
  health check (``/api/version``, every 15 s) until it passes again. It does
  not read the model from the request: pull the models API clients use on
  every Ollama host.
- ``llm_ollama_models`` places models: with ``llm_pull_models: true``, each
  host pulls its list, plus the embedding and task models; an empty list
  pulls the best fitting model per use case. Models are never removed: run
  ``podman exec llm-ollama-ollama ollama rm <model>`` on the host.
  ``pull-models.sh --models`` does the same by hand.
- ``check-services.sh`` on the stack's host checks each Ollama host through
  the tunnel.
- The Ollama hosts hold only models, which are pulled again: they have no
  backups.

Emptying the group brings Ollama back on the stack's host at the next run,
without models. A host removed from the group keeps running until you stop
it.

To rehearse this in VMs, build the Ollama host's VM with ``--wg-port`` and
set its ``llm_wg_endpoint`` to ``10.0.2.2:<port>``, the host as seen from
the other VM.

----

Updating the stack
------------------

.. code-block:: bash

   # Re-run the playbook to pick up any changes (idempotent):
   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml

Backups
~~~~~~~

Backups go to a `restic <https://restic.net/>`_ repository, which encrypts,
deduplicates and prunes them. Each snapshot holds:

- the Open WebUI volume (users, chats, settings)
- the pgvector volume (document vectors)
- the Caddy volume (its local CA, which clients may trust)
- ``~/.config/ollama`` (keys and passwords: the pgvector volume can only be
  opened with the password it was created with; the TLS CA and
  certificates)

Models are not backed up: pull them again with ``pull-models.sh``. Nor is
Open Terminal's home, the agents' scratch space.

Snapshots are taken:

- every night, by ``llm-companion-backup.timer`` (04:00 by default), tagged
  ``nightly``; 7 daily, 4 weekly and 6 monthly ones are kept. Each night
  also reads back a random tenth of the stored data, so that data that can
  no longer be read fails the backup and stops its ping.
- before the playbook restarts the stack for a change to the manifest, the
  secrets, the Quadlet unit or the Ollama image, tagged ``pre-update``; the
  newest ``llm_backup_keep`` (3) are kept. If this backup fails, the play
  stops with the service stopped, before the new release touches the data.
  Fix the repository, or its setting and re-run the playbook, which leaves
  the service stopped; then run ``~/.local/bin/llm-companion-backup.sh
  pre-update`` and start the service.

The service stops for about a minute while the volumes are exported. The
repository is ``~/llm-companion-backups/restic`` unless
``llm_backup_restic_repository`` names another, e.g. ``sftp:user@host:/path``
or an S3 bucket, with its credentials in ``~/.config/ollama/restic.env``.
The default is on the host's own disk, which does not survive losing the
host or the disk: set ``llm_backup_restic_repository`` to another host or
a bucket in production.
Keep a copy of the repository password, ``~/.config/ollama/restic-password``,
off the host: without it the backups cannot be read. Earlier releases saved
unencrypted ``llm-*-<timestamp>.tar`` archives in
``~/llm-companion-backups/``, which are no longer pruned: delete them once
``restic snapshots`` lists a snapshot. Set
``llm_backup_ping_url`` to a dead-man monitor's URL to be alerted when the
nightly backups stop.

.. code-block:: bash

   systemctl --user start llm-companion-backup   # back up now
   journalctl --user -u llm-companion-backup     # last runs
   export RESTIC_REPOSITORY=~/llm-companion-backups/restic
   export RESTIC_PASSWORD_FILE=~/.config/ollama/restic-password
   restic snapshots                              # --tag pre-update for those only
   restic restore <snapshot> --target /tmp/llm-restore

The archives are restored under ``/tmp/llm-restore``, in the path the backup
ran from (``home/<user>/.cache/llm-companion-backup/``). To restore them,
replace the volumes rather than import over them: files the archive does not
have, such as newer PostgreSQL WAL, would stay. In that directory:

.. code-block:: bash

   systemctl --user stop llm-companion
   for v in llm-open-webui-data llm-pgvector-data llm-caddy-data; do
       podman volume rm -f "$v"
       podman volume create "$v"
       podman volume import "$v" "$v.tar"
   done
   systemctl --user start llm-companion

On a new host, restore the secrets before the first playbook run, or it
generates new ones that do not match the restored volumes. Run
``ansible-playbook`` itself, which does not start the service, rather than
``setup-host.sh``, then restore the volumes as above:

.. code-block:: bash

   mkdir -p ~/.config && tar -C ~/.config -xf llm-secrets.tar
   ansible-playbook ... ansible/site.yml

Open WebUI and PostgreSQL migrate their data forward only. To go back to an
earlier release after an upgrade, check out the earlier release, run the
playbook, then restore the ``pre-update`` snapshot taken before the upgrade
as above.

Restore drill
~~~~~~~~~~~~~

``scripts/restore-drill.sh`` proves that a snapshot can be restored. It
runs on a machine with KVM and this repository, restores the snapshot
there, so that the repository password stays on that machine, builds a VM
(`Deploy in a QEMU/KVM VM`_), restores the secrets and volumes into it as on
a new host, then checks that the services are healthy, that the backed-up
admin password signs in and that Open WebUI opens PostgreSQL. It fails at
the first error and deletes the VM. Building the VM takes most of its run
time.

.. code-block:: bash

   export RESTIC_REPOSITORY=sftp:user@server:/home/user/llm-companion-backups/restic
   export RESTIC_PASSWORD_FILE=~/.config/llm-companion/restic-password
   ./scripts/restore-drill.sh                     # latest snapshot
   ./scripts/restore-drill.sh --snapshot <id>     # restic snapshots lists them

Check out the release the host runs first: the VM is built from the
checkout. To run the drill every month, add a user timer on that machine;
with an ``sftp:`` repository, its SSH key must log in to the server without
a prompt, and the server's host key must be in ``~/.ssh/known_hosts``:

.. code-block:: ini

   # ~/.config/systemd/user/llm-restore-drill.service
   [Service]
   Type=oneshot
   TimeoutStartSec=1h
   Environment=NO_COLOR=1
   Environment=RESTIC_REPOSITORY=sftp:user@server:/home/user/llm-companion-backups/restic
   Environment=RESTIC_PASSWORD_FILE=%h/.config/llm-companion/restic-password
   ExecStart=%h/llm-companion/scripts/restore-drill.sh

   # ~/.config/systemd/user/llm-restore-drill.timer
   [Timer]
   OnCalendar=monthly
   Persistent=true

   [Install]
   WantedBy=timers.target

Enable it with ``systemctl --user enable --now llm-restore-drill.timer``;
failures are in ``journalctl --user -u llm-restore-drill``.

Rehearsing an upgrade
~~~~~~~~~~~~~~~~~~~~~

To try a release on a copy of the data first, run the drill with the
release the host runs and keep its VM, then check out the new release, run
the playbook against the VM and check it:

.. code-block:: bash

   ./scripts/restore-drill.sh --keep              # VM "drill", SSH on port 2224
   git checkout <new release>
   # Keep the VM's backups and pings away from the production repository
   # and monitors, as the drill does:
   ansible-playbook -i <inventory with the VM: 127.0.0.1, port 2224> ansible/site.yml \
       -e llm_backup_schedule= -e llm_backup_ping_url= -e llm_healthcheck_url= \
       -e llm_public_hostname= -e 'llm_backup_restic_repository={{ llm_backup_dir }}/restic'
   ./scripts/vm.sh check --name drill
   ./scripts/vm.sh functional-check --name drill
   ./scripts/vm.sh clean --name drill

Health check
~~~~~~~~~~~~

A user timer (``llm-companion-healthcheck.timer``) runs
``check-services.sh`` every 5 minutes; failures are in
``journalctl --user -u llm-companion-healthcheck``. When the checks pass, it
requests ``llm_healthcheck_url``, if set: a dead-man monitor such as
healthchecks.io or an Uptime Kuma push monitor then alerts when the requests
stop, which also covers a host that is down or offline. Give the monitor a
grace time longer than the nightly backup's stop.

The stack exports no metrics: this check and its ping are its monitoring.

Logs
~~~~

The containers and the units log to the user's journal: ``journalctl
--user``, which ``podman logs`` also reads. journald keeps it in
``/var/log/journal`` and by default limits it by size only, to 10 % of the
file system and at most 4 GiB. To also limit its age, set
``MaxRetentionSec=`` in ``/etc/systemd/journald.conf``.

Open WebUI keeps its settings in its database and reads its environment
only on first start, so the stack writes the settings it manages into that
database on every start: the task model and the embedding model, web search
through SearXNG, the Ollama URL, the role of new sign-ups (``pending``) and
the default ``think`` parameter (``llm_chat_thinking``). Changes to these in
the admin UI are reverted at the next restart; change them in the template
or the Ansible variables instead. Every other setting stays under the admin
UI's control.

Images are pinned by version and digest in ``kube/stack.yml.j2`` and the
``Dockerfile``, so a tag pushed again cannot change what runs. The playbook
pulls the images before it starts or restarts the service, so that a slow
download cannot push the start past the unit's 300 s start timeout.

Images change only when a commit bumps these versions; there are no
automatic updates.

----

Per-client keys
---------------

Give each device or person its own key, so one can be revoked without
touching the others. List them in ``ansible/group_vars/all.yml`` or the
host's inventory entry:

.. code-block:: yaml

   llm_clients:
     - name: laptop
     - name: phone
       searxng: true    # also accept its key on /searxng/

After a playbook run, each client's keys are in
``~/.config/ollama/clients/<name>.env`` on the host (``OLLAMA_API_KEY`` and
``SEARXNG_API_KEY``); copy them to that client. Remove an entry and re-run
the playbook to revoke its keys: Caddy stops accepting them and the file is
deleted. The host keys keep working either way, and the health checks use
them.

Rotating the API key
--------------------

.. code-block:: bash

   ./scripts/generate-api-key.sh            # generates a new key, overwrites api-key.env
   # Then re-run Ansible to update the Secret and restart the pod:
   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml
   # Update opencode.json on all client machines

Rotating the other secrets
--------------------------

The playbook generates each file of ``~/.config/ollama/`` that is missing,
then restarts the stack with it. To rotate the SearXNG key
(``searxng-api-key.env``), ``searxng-secret.env`` or ``webui-secret.env``,
delete the file and re-run the playbook. A new ``webui-secret.env`` signs
everyone out of Open WebUI.

A new ``open-terminal-api-key.env`` also needs the new key in Open WebUI's
Open Terminal connection (Admin → Connections), which keeps
the key it was given.

PostgreSQL keeps the password the pgvector volume was created with, so
change it in the database first, then in the file:

.. code-block:: bash

   new=$(openssl rand -hex 32)
   echo "ALTER ROLE CURRENT_USER PASSWORD :'pw';" |
       podman exec -i -e PW="$new" llm-companion-pgvector \
       sh -c 'psql -q -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v pw="$PW"'
   (umask 077; echo "PGVECTOR_PASSWORD=$new" > ~/.config/ollama/pgvector-password.env)
   ansible-playbook ... ansible/site.yml

``open-webui-admin.env`` only sets the admin password when the account is
first created; change it in Open WebUI instead.

With Ollama hosts, delete ``ollama-backend-key.env`` and run the playbook
on the stack's host and the Ollama hosts together.

To replace a host's CA and every certificate it signed, delete
``~/.config/ollama/tls/ca.names`` and run the playbook on the host and, if
it runs Ollama for other hosts, on them as well. To reissue one
certificate, delete its ``.san`` file. To replace a WireGuard
key, delete ``/etc/wireguard/llm-companion.key`` and
``llm-companion.pub`` on the host and run the playbook on it and its peers.

The restic password protects every snapshot. To change it, add a key with
the new password, write the password to the file, and remove the old key;
then update the copy kept off the host:

.. code-block:: bash

   export RESTIC_REPOSITORY=~/llm-companion-backups/restic
   export RESTIC_PASSWORD_FILE=~/.config/ollama/restic-password
   new=$(mktemp) && openssl rand -hex 32 > "$new"    # mktemp: mode 0600
   restic key add --new-password-file "$new"
   old=$(restic key list --json | python3 -c 'import json,sys; print(next(k["id"] for k in json.load(sys.stdin) if k["current"]))')
   cp "$new" ~/.config/ollama/restic-password && rm "$new"
   restic key remove "$old"

----

Useful commands
---------------

.. code-block:: bash

   # Service status
   systemctl --user status llm-companion

   # Logs
   journalctl --user -u llm-companion -f

   # Restart the stack's pods; Ollama has its own service
   systemctl --user restart llm-companion
   systemctl --user restart llm-ollama

   # List installed models
   podman exec llm-ollama-ollama ollama list

   # Pull a model manually
   podman exec -it llm-ollama-ollama ollama pull qwen3.5:4b

   # Apply a Caddyfile change: edit caddy/Caddyfile, re-run the playbook, then
   # restart (the ConfigMap is read when the pod is created)
   systemctl --user restart llm-companion

   # Check SearXNG logs
   podman logs llm-companion-searxng

   # Test SearXNG directly (from inside the pod network)
   podman exec llm-companion-searxng wget -qO- --ca-certificate=/etc/llm-companion/ca-bundle.pem \
       'https://localhost:8888/search?q=test&format=json' | head -c 200

   # Test SearXNG via Caddy proxy (SearXNG Bearer token required)
   SKEY=$(grep SEARXNG_API_KEY ~/.config/ollama/searxng-api-key.env | cut -d= -f2-)
   curl -sk -H "Authorization: Bearer $SKEY" \
       'https://localhost:8080/searxng/search?q=test&format=json' | head -c 200

   # Test auth
   KEY=$(grep OLLAMA_API_KEY ~/.config/ollama/api-key.env | cut -d= -f2-)
   curl -sk -H "Authorization: Bearer $KEY" https://localhost:8080/ollama/api/tags

   # SELinux denials
   sudo ausearch -m avc -ts recent | tail -30

   # Check running pod and containers
   podman pod ps
   podman ps --pod

----

Troubleshooting
---------------

**Web search returns no results in Open WebUI**

Check that SearXNG is running and responding:

.. code-block:: bash

   podman logs llm-companion-searxng
   podman exec llm-companion-searxng wget -qO- --ca-certificate=/etc/llm-companion/ca-bundle.pem \
       'https://localhost:8888/search?q=test&format=json' | head -c 200

If SearXNG has not started yet, wait for the readiness probe (10 s initial delay).
If the JSON response is missing, confirm ``formats: [html, json]`` is present in
the ``searxng-settings.yml`` key of the ConfigMap in ``kube/stack.yml.j2``.

----

**Caddy fails to start — secrets not found**

The ``llm-companion-secrets`` Kubernetes Secret must exist before the pod starts.
Re-run the Ansible playbook — it generates and applies the secret automatically:

.. code-block:: bash

   ansible-playbook -i ansible/inventory/hosts.yml ansible/site.yml

**Ollama API returns 401 from OpenCode**

Check that the ``Authorization`` header in ``opencode.json`` matches the key in
``~/.config/ollama/api-key.env``. Keys are case-sensitive.

**Open WebUI can't reach Ollama ("Connection refused")**

Open WebUI reaches Ollama through the ``llm-ollama`` service, which
``llm-companion`` starts. Check that it runs, then the Ollama container
logs:

.. code-block:: bash

   systemctl --user status llm-ollama
   podman logs llm-ollama-ollama

If Ollama has not yet started, wait and retry. If it crashed, check:

.. code-block:: bash

   journalctl --user -u llm-companion -n 100

**Pulling models inside the VM**

SSH into the VM and run the pull script directly:

.. code-block:: bash

   ./scripts/vm.sh console
   pull-models.sh

**``systemctl --user`` fails over SSH ("Failed to connect to bus")**

.. code-block:: bash

   export XDG_RUNTIME_DIR=/run/user/$(id -u)
   systemctl --user status llm-companion

**Port 443 unreachable from other hosts**

.. code-block:: bash

   sudo nft list chain inet llm_companion prerouting   # the 443 redirect
   sudo firewall-cmd --get-active-zones  # the interface must be in llm-companion
   sudo ufw status verbose               # Debian
   curl -k https://localhost:8080/       # verify Caddy responds

Port 8080 is dropped for other hosts by design: use 443.

If ``llm_allowed_networks`` is set, the client's address must be in one of
the listed networks. An interface that NetworkManager binds to another zone
keeps that zone's rules: unset its zone with
``nmcli connection modify <name> connection.zone ""``.

**Slow replies or long reasoning blocks from Qwen3.5, MiMo or LFM3**

These models think by default. Disable thinking per request (see the
**Thinking** note in the model catalogue).

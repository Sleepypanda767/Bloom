import Foundation

/// Zero-latency (<1ms) on-demand skill playbook router.
/// Appends at most the top 2 matching domain playbooks to the turn context
/// so the base system prompt stays compact and LM Studio's KV cache stays warm.
enum SkillPlaybookRouter {
    struct Playbook: Sendable {
        let id: String
        let title: String
        let keywords: [String: Int]
        let guidance: String
    }

    private static let minScoreThreshold = 3
    private static let maxSelected = 2

    static let playbooks: [Playbook] = [
        Playbook(
            id: "email_and_contacts",
            title: "Email & Contacts",
            keywords: [
                "email": 4, "emails": 4, "mail": 3, "gmail": 5, "inbox": 4, "unsubscribe": 5,
                "phishing": 5, "draft": 3, "reply": 2, "label": 2, "triage": 4,
                "attachment": 3, "attachments": 3, "contact": 4, "contacts": 4, "vcard": 5,
                "dedupe": 3, "newsletter": 3
            ],
            guidance: "Prefer connected Gmail/Workspace MCP tools over GUI clicks. Summarize and triage by priority/labels. Create DRAFT-only replies unless the user explicitly approves sending via SafetyGate. Flag suspicious senders/links for phishing without clicking them. For contact export/dedupe, operate read-only first and write clean CSV/vCard via file_ops."
        ),
        Playbook(
            id: "calendar_and_planning",
            title: "Calendar & Planning",
            keywords: [
                "calendar": 4, "schedule": 3, "agenda": 4, "meeting": 4, "meetings": 4,
                "timeblock": 5, "time-block": 5, "conflict": 4, "reschedule": 4,
                "recurring": 4, "countdown": 3, "focus": 3, "pomodoro": 4, "deadline": 3,
                "reminder": 3, "reminders": 3, "alarm": 3, "timer": 3, "standup": 3
            ],
            guidance: "Use manage_schedule for ONE-OFF countdown timers (Apple Clock native), reminders, alarms, calendar lists, and open_next_meeting. ANY recurring or scheduled routine ('every day...', 'daily...', 'every Monday...', 'every 2 hours...', 'create an automation to...') MUST call manage_automations — NEVER manage_schedule(create_timer). Check existing events for conflicts before adding new blocks. For focus mode routines, batch system_control(dnd/keep_awake), manage_window(minimize_others), and manage_schedule(create_timer)."
        ),
        Playbook(
            id: "files_and_pdfs",
            title: "Files & PDFs",
            keywords: [
                "file": 2, "files": 3, "folder": 3, "downloads": 4, "desktop": 2, "organize": 4,
                "sort": 3, "duplicate": 5, "duplicates": 5, "hash": 4, "checksum": 5, "sha256": 5,
                "exif": 5, "rename": 4, "pdf": 5, "pdfs": 5, "merge": 3, "split": 3, "watermark": 4,
                "encrypt": 4, "rotate": 3, "compress": 3, "zip": 4, "unzip": 4, "diff": 3
            ],
            guidance: "Use file_ops for listing, finding, organizing, zip/unzip, merge_pdfs, compress_pdf, and Trash-only deletion (never rm -rf). For PDF split/OCR/encrypt/watermark/rotate, SHA-256 checksums, duplicate hashing, EXIF rename, or folder diff, use run_local_script(language: \"python3\", dry_run: true first when modifying many files)."
        ),
        Playbook(
            id: "docs_and_writing",
            title: "Docs & Writing",
            keywords: [
                "proofread": 5, "rewrite": 4, "tone": 3, "resume": 5, "cv": 4, "cover": 3,
                "letter": 3, "citation": 5, "citations": 5, "apa": 5, "mla": 4, "essay": 4,
                "docx": 5, "markdown": 4, "contract": 4, "legal": 4, "clause": 4, "plain": 2,
                "summarize": 3, "summary": 3, "notes": 2, "report": 3, "grammar": 4
            ],
            guidance: "Keep edits scoped: use replace_text for targeted changes inside an open note/document (never clear_first on long docs). For DOCX/PDF/Markdown export, use run_local_script(python3 with python-docx/pandoc/reportlab if installed) or file_ops(write_text_file). Add plain-English summaries alongside legal rewrites with a brief non-lawyer caveat."
        ),
        Playbook(
            id: "spreadsheets_and_data",
            title: "Spreadsheets & Data",
            keywords: [
                "csv": 5, "excel": 5, "xlsx": 5, "spreadsheet": 5, "sheet": 3, "sheets": 4,
                "pivot": 5, "chart": 4, "formula": 4, "formulas": 4, "budget": 4, "cgpa": 5,
                "gpa": 4, "emi": 5, "gst": 5, "tax": 3, "invoice": 4, "reconcile": 5,
                "reconciliation": 5, "dataset": 4, "table": 3, "columns": 3, "analytics": 4
            ],
            guidance: "Use run_local_script(language: \"python3\") with csv/openpyxl/pandas (checking installed libraries cleanly) to clean CSVs, compute budget/CGPA/EMI/GST/reconciliation, generate Excel formulas, pivot summaries, and charts. Verify row counts and save outputs cleanly with file_ops or script output path."
        ),
        Playbook(
            id: "presentations",
            title: "Presentations & Decks",
            keywords: [
                "slide": 4, "slides": 5, "deck": 5, "presentation": 5, "pptx": 5,
                "powerpoint": 5, "keynote": 5, "speaker": 3, "pitch": 4, "outline": 3
            ],
            guidance: "Generate structured slide outlines and speaker notes first. Use run_local_script(python3 with python-pptx) to build/export .pptx decks cleanly, or drive Keynote via AppleScript/open_file when Keynote format is requested. Keep slides concise (max 5 bullets per slide)."
        ),
        Playbook(
            id: "web_research_and_shopping",
            title: "Web Research & Shopping",
            keywords: [
                "research": 4, "compare": 4, "comparison": 4, "price": 4, "prices": 4,
                "cheapest": 4, "deal": 3, "buy": 3, "shop": 4, "shopping": 4, "cart": 5,
                "flight": 4, "flights": 4, "hotel": 4, "itinerary": 5, "trip": 3, "travel": 4,
                "review": 3, "reviews": 3, "benchmark": 3, "sources": 3
            ],
            guidance: "Use open_url or Playwright MCP to gather facts from multiple sources. Summarize concisely with prices/links/pros-cons. When building a shopping cart or booking itinerary, ALWAYS STOP before checkout/payment and hand control back to the user."
        ),
        Playbook(
            id: "coding_and_dev",
            title: "Coding & Dev",
            keywords: [
                "git": 5, "commit": 4, "branch": 4, "pr": 3, "diff": 3, "test": 3, "tests": 4,
                "pytest": 5, "lint": 5, "refactor": 5, "docker": 5, "container": 4, "build": 3,
                "compile": 4, "debug": 4, "console": 3, "error": 2, "secret": 4, "secrets": 4,
                "repo": 4, "code": 3, "npm": 4, "cargo": 4, "swift": 3, "python": 3
            ],
            guidance: "Prefer cli_open_tab/cli_send/cli_read_output or run_local_script (with working_dir scoped to the repo) for git status/diff, tests, linters, Docker checks, and secret scanning. Never force-push, delete branches, or expose API keys/.env contents."
        ),
        Playbook(
            id: "photos_and_design",
            title: "Photos & Design",
            keywords: [
                "photo": 4, "photos": 4, "image": 3, "images": 3, "background": 3, "remove": 2,
                "passport": 5, "crop": 4, "collage": 5, "qr": 5, "qrcode": 5, "contrast": 4,
                "palette": 4, "resize": 4, "heic": 5, "png": 3, "jpg": 3, "jpeg": 3, "watermark": 4,
                "strip": 3, "metadata": 4, "thumbnail": 4, "icon": 3
            ],
            guidance: "Use file_ops(convert_images/resize_image) for fast sips operations. For passport crop, EXIF stripping, collage, watermark, contrast check, QR code generation, or background removal, use run_local_script(python3 with PIL/Pillow/qrcode/rembg if available) and report missing optional packages clearly."
        ),
        Playbook(
            id: "audio_and_video",
            title: "Audio & Video",
            keywords: [
                "video": 4, "audio": 4, "ffmpeg": 5, "mp4": 5, "mov": 4, "mp3": 5, "wav": 4,
                "gif": 5, "subtitle": 5, "subtitles": 5, "srt": 5, "transcribe": 5,
                "silence": 5, "trim": 4, "normalize": 5, "loudness": 4, "vertical": 4,
                "reel": 3, "shorts": 2, "podcast": 4, "clip": 3, "bitrate": 4
            ],
            guidance: "Use run_local_script(bash/python3) invoking ffmpeg/ffprobe for trimming silence, generating GIFs, vertical 9:16 cuts, compressing MP4/MOV, normalizing audio (loudnorm), and extracting audio/subtitles. Preview target output path and never overwrite the source file."
        ),
        Playbook(
            id: "system_and_troubleshooting",
            title: "System & Troubleshooting",
            keywords: [
                "slow": 4, "lag": 4, "battery": 5, "cpu": 4, "ram": 4, "memory": 3,
                "disk": 5, "storage": 4, "space": 3, "startup": 5, "login": 3, "wifi": 5,
                "wi-fi": 5, "bluetooth": 5, "printer": 5, "firewall": 5, "specs": 4,
                "hardware": 4, "brightness": 4, "volume": 4, "dark": 2, "wallpaper": 4,
                "dock": 4, "diagnose": 4, "freeze": 4, "crash": 3, "network": 3, "speed": 3
            ],
            guidance: "Start with read-only diagnostics: system_control(battery_status, top_processes, internet_speed) or read-only run_local_script (df -h, system_profiler, launchctl list, lpstat). Only toggle/restart services or clean items after SafetyGate approval when destructive."
        ),
        Playbook(
            id: "coach_and_accessibility",
            title: "Coach & Accessibility",
            keywords: [
                "guide": 4, "teach": 5, "show": 2, "where": 2, "explain": 3, "walkthrough": 5,
                "step-by-step": 5, "dry": 3, "plan": 3, "preview": 3, "narrate": 4,
                "accessibility": 5, "caption": 4, "captions": 4, "aloud": 4, "read": 2,
                "cursor": 3, "quiz": 4, "tutor": 4
            ],
            guidance: "In Guide Mode or teaching requests, use highlight_region(element_id, label) and explain each step plainly without clicking. For dry-run / 'explain plan before acting' requests, list every planned step and wait for explicit approval before mutating anything. Use system_control(read_aloud) when spoken readout is requested."
        )
    ]

    /// Scores the transcript against all domain playbooks in <1ms and returns the top 0–2 compact matches.
    static func match(transcript: String) -> [Playbook] {
        let lower = transcript.lowercased()
        let rawTokens = lower
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .filter { !$0.isEmpty }
        let tokenSet = Set(rawTokens)
        let mentionsInAppFolderHost = !tokenSet.isDisjoint(with: ["notes", "mail", "safari", "bookmarks", "reminders"])

        var scored: [(playbook: Playbook, score: Int)] = []
        scored.reserveCapacity(playbooks.count)

        for pb in playbooks {
            var score = 0
            for (keyword, weight) in pb.keywords {
                if pb.id == "files_and_pdfs" && keyword == "folder" && mentionsInAppFolderHost {
                    continue
                }
                if keyword.contains("-") || keyword.contains(" ") {
                    if lower.contains(keyword) { score += weight }
                } else if tokenSet.contains(keyword) {
                    score += weight
                }
            }
            if score >= minScoreThreshold {
                scored.append((pb, score))
            }
        }

        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.playbook.id < $1.playbook.id
        }
        return Array(scored.prefix(maxSelected).map(\.playbook))
    }

    /// Formats matched playbooks into a compact turn-context block (empty string if none cross threshold).
    static func contextBlock(for transcript: String) -> String {
        let matched = match(transcript: transcript)
        guard !matched.isEmpty else { return "" }
        let body = matched.map { "- [\($0.title)] \($0.guidance)" }.joined(separator: "\n")
        return "\n[Active Playbooks]\n\(body)\n[/Active Playbooks]"
    }
}

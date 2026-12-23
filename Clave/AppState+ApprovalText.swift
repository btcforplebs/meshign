import Foundation

/// What a request that needs a tap says: the iPhone's root alert, and the
/// Mac's alert and menu bar panel.
extension AppState {
    /// Title is method-aware (sign vs encrypt vs decrypt) and shows the
    /// chain position (e.g. "(2 of 3)") when 2+ requests are stacked so
    /// users know how deep the chain runs and how far through they are.
    /// Position tracks `chainPosition`/`chainTotal` from AppState so the
    /// number stays synced as Approve/Deny advance through the queue —
    /// "1 of 3" → "2 of 3" → "3 of 3" rather than "1 of 3" → "1 of 2"
    /// → "1 of 1" (pre-build-59 bug).
    var approvalAlertTitle: String {
        guard let request = activeApprovalRequest else { return "" }
        let base: String
        switch request.method {
        case "sign_event":
            base = "Approve Signing Request"
        case "nip04_encrypt", "nip44_encrypt":
            base = "Approve Encryption Request"
        case "nip04_decrypt", "nip44_decrypt":
            base = "Approve Decryption Request"
        case "nip44v3_encrypt":
            base = "Approve v3 Encryption"
        case "nip44v3_decrypt":
            base = "Approve v3 Decryption"
        default:
            base = "Approve Request"
        }
        let total = chainTotal
        let position = chainPosition
        return total > 1 ? "\(base) (\(position) of \(total))" : base
    }

    func approvalAlertMessage(for request: PendingRequest) -> String {
        var lines: [String] = []
        let clientLabel = SharedStorage.getClientPermissions(for: request.clientPubkey)?.name
            ?? "Client …\(request.clientPubkey.suffix(8))"
        lines.append("From: \(clientLabel)")

        if request.method == "sign_event", let kind = request.eventKind {
            lines.append(KnownKinds.label(for: kind))
        } else if let v3Kind = request.v3Kind {
            // v3 messages bind (kind, scope) into the MAC, so showing them here
            // is cryptographically meaningful — they're what gives the prompt
            // its trustworthiness vs the opaque v2 prompts above. Tap into the
            // inbox detail view for the full grant Picker (Once / kind / kind+scope).
            lines.append(KnownKinds.label(for: Int(v3Kind)))
            if let scope = request.v3Scope, !scope.isEmpty {
                lines.append("Scope: \u{201C}\(scope)\u{201D}")
            }
            switch KnownKinds.sensitivityTier(for: Int(v3Kind)) {
            case .tierS:
                lines.append("⚠️ Highly sensitive — only approve if you initiated this right now")
            case .tierA:
                lines.append("⚠️ Sensitive context")
            case .tierB, .normal:
                break
            }
        } else {
            lines.append("Method: \(request.method)")
        }

        if accounts.count > 1 {
            let pubkey = request.signerPubkeyHex.isEmpty
                ? signerPubkeyHex
                : request.signerPubkeyHex
            let label = accounts.first(where: { $0.pubkeyHex == pubkey })?.displayLabel
                ?? String(pubkey.prefix(8))
            lines.append("Signing as: @\(label)")
        }

        return lines.joined(separator: "\n")
    }
}

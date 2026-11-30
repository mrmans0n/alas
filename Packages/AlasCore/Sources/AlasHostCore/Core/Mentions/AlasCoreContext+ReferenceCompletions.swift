import Foundation
import AlasFoundation
import AlasModel
import AlasIntegrations
import AlasSessions

/// What `#` and `!` offer in a composer: requests and issues Alas already
/// knows for the worktree's repository. Nothing here asks the code host.
extension AlasCoreContext {
    /// Most relevant first: worktree `worktreeId`'s own pull or merge
    /// requests, its gg stack, its attached issue, the references in
    /// `transcript` newest first, then the requests of the project's other
    /// worktrees. Only `remote`'s repository counts.
    public func upstreamReferenceCandidates(
        worktreeId: String, remote: CodeHostRemote, transcript: ACPTranscript?
    ) -> [UpstreamReferenceCandidate] {
        guard let worktree = listedWorktree(id: worktreeId) else { return [] }
        var candidates = knownReviewRequests(in: worktree.id, remote: remote)
        if let stack = GGStackSummaryStore.shared.inventories[worktree.path.path]?.stack {
            candidates += stack.entries.reversed().compactMap { entry in
                entry.prNumber.map {
                    UpstreamReferenceCandidate(
                        reference: CodeHostReference(sigil: remote.kind.reviewRequestSigil, number: $0),
                        title: entry.title,
                        kind: .reviewRequest,
                        state: entry.prState.map(Self.summaryState)
                    )
                }
            }
        }
        if let issue = projects.issueAttachment(projectId: worktree.projectId, worktreeId: worktree.id),
           let match = UpstreamReferenceText.urlReferences(
               in: issue.canonicalURL.absoluteString, repository: remote.codeHost
           ).first {
            candidates.append(UpstreamReferenceCandidate(reference: match.reference, title: issue.title, kind: .issue))
        }
        if let transcript {
            let texts = transcript.messages.reversed().compactMap { message -> String? in
                switch message {
                case .user(_, _, let text, _, _, _): text
                case .agent(_, _, let stream): stream.value
                default: nil
                }
            }
            candidates += UpstreamReferenceCompletion.transcriptReferences(in: texts, repository: remote.codeHost)
                .map { UpstreamReferenceCandidate(reference: $0) }
        }
        for sibling in projects.worktrees(projectId: worktree.projectId) where sibling.id != worktree.id {
            candidates += knownReviewRequests(in: sibling.id, remote: remote)
        }
        return UpstreamReferenceCompletion.merged(candidates)
    }

    /// The request the worktree's review status found, then the shepherded
    /// ones, single and stacked, newest number first.
    private func knownReviewRequests(in worktreeID: String, remote: CodeHostRemote) -> [UpstreamReferenceCandidate] {
        var requests: [UpstreamReferenceCandidate] = []
        if let request = reviewLoops[worktreeID]?.snapshot?.reviewRequest, request.remote.isSameRepository(as: remote) {
            requests.append(UpstreamReferenceCandidate(reviewRequest: request))
        }
        let shepherded = reviewShepherd.records.values
            .filter { $0.id.worktreeID == worktreeID && $0.remote.isSameRepository(as: remote) }
            .sorted { $0.id.requestNumber > $1.id.requestNumber }
        for record in shepherded {
            if let request = reviewShepherd.snapshots[record.id]?.reviewRequest {
                requests.append(UpstreamReferenceCandidate(reviewRequest: request))
            } else {
                requests.append(UpstreamReferenceCandidate(
                    reference: CodeHostReference(sigil: remote.kind.reviewRequestSigil, number: record.id.requestNumber),
                    kind: .reviewRequest
                ))
            }
        }
        let stacks = stackShepherd.records.values
            .filter { $0.id.worktreeID == worktreeID && $0.remote.isSameRepository(as: remote) }
            .sorted { $0.id.stackName < $1.id.stackName }
        for stack in stacks {
            for entry in stack.entries.reversed() {
                if let request = stackShepherd.requests[stack.id]?[entry.requestNumber] {
                    requests.append(UpstreamReferenceCandidate(reviewRequest: request))
                } else {
                    requests.append(UpstreamReferenceCandidate(
                        reference: CodeHostReference(sigil: remote.kind.reviewRequestSigil, number: entry.requestNumber),
                        title: entry.title,
                        kind: .reviewRequest
                    ))
                }
            }
        }
        return requests
    }

    private static func summaryState(_ state: GGPRState) -> CodeHostReferenceSummary.State {
        switch state {
        case .open: .open
        case .draft: .draft
        case .merged: .merged
        case .closed: .closed
        }
    }
}

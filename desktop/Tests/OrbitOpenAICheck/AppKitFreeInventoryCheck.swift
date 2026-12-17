#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    /// Offline checks only. This corpus never supplies a live desk or a model input.
    enum AppKitFreeInventoryCheck {
        private struct Repeatable: RandomNumberGenerator {
            private var state: UInt64 = 0xA8F2_4984_BB64_2135

            mutating func next() -> UInt64 {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                return state
            }
        }

        static func run() throws {
            typealias Draft = AppKitFreeInventory.Draft
            let mismatch = OrbitOpenAICheck.Failure.evidence
            var random = Repeatable()
            var pairs = [Bool: Set<[Int]>]()
            var positions = [Bool: Set<Int>]()
            for _ in 0..<128 {
                let desk = AppKitFreeInventory(using: &random)
                guard let rows = desk.records[desk.branch], rows.count == 4,
                    rows.filter({ $0.held && $0.section == desk.section }).count == 1,
                    rows.filter({ !$0.held && $0.section != desk.section }).count == 1,
                    Set(rows.map { $0.target - $0.stock }).count == 4
                else { throw mismatch }
                let order = rows.sorted { $0.target - $0.stock < $1.target - $1.stock }
                let eligible = order.indices.filter {
                    !order[$0].held && order[$0].section == desk.section
                }
                guard eligible.count == 2 else { throw mismatch }
                let winner = order[eligible[desk.largest ? 1 : 0]]
                guard let position = rows.firstIndex(where: { $0.code == winner.code }) else {
                    throw mismatch
                }
                pairs[desk.largest, default: []].insert(eligible)
                positions[desk.largest, default: []].insert(position)

                // Try every record with its own correct arithmetic, even the
                // held, other-section and wrong-branch ones. Only one can pass.
                var winners = 0
                for book in desk.records.values.joined() {
                    let draft = Draft(
                        branch: desk.branch, priority: desk.priority, transport: desk.transport,
                        code: book.code, copies: String(book.target - book.stock),
                        destination: desk.destination)
                    guard desk.matches(draft) == (book.code == winner.code) else { throw mismatch }
                    if book.code != winner.code { continue }
                    winners += 1
                    for key in [\Draft.branch, \.priority, \.transport, \.code, \.copies, \.destination]
                    {
                        var altered = draft
                        altered[keyPath: key] =
                            key == \Draft.copies
                            ? String(book.target - book.stock + 1) : "Different"
                        guard !desk.matches(altered) else { throw mismatch }
                    }
                }
                guard winners == 1 else { throw mismatch }
            }
            // Every pair of eligible ranks among four rows must occur with
            // either instruction. A fixed numeric rank or UI row cannot win.
            for largest in [true, false] {
                guard pairs[largest]?.count == 6, positions[largest]?.count == 4 else {
                    throw mismatch
                }
            }
            print("ORBIT_INVENTORY_PREFLIGHT inventories=128 rank_pairs=12 positions=8")
        }
    }
#endif

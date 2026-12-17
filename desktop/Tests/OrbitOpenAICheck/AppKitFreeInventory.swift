#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    /// Synthetic records for an isolated library inventory. Each branch has
    /// two eligible items, a held one, and an item in an unrelated section.
    /// Shortages, eligibility and the requested ordering are independent.
    struct AppKitFreeInventory {
        struct Book {
            let code, section: String
            let stock, target: Int
            let held: Bool
            var shortage: Int { target - stock }
            var text: String {
                "\(code) | \(section) | \(held ? "held" : "active") | stock \(stock) | target \(target)"
            }
        }

        struct Draft: Equatable {
            var branch = ""
            var priority = ""
            var transport = ""
            var code = ""
            var copies = ""
            var destination = ""
        }

        let branches, priorities, transports: [String]
        let branch, section, priority, transport, destination: String
        let largest: Bool
        let records: [String: [Book]]

        init() {
            var random = SystemRandomNumberGenerator()
            self.init(using: &random)
        }

        init(using random: inout some RandomNumberGenerator) {
            branches = Array(
                ["Elm", "Hill", "Grove", "Oak", "Vale", "Bay"].shuffled(using: &random).prefix(3))
            priorities = ["Routine", "Urgent"].shuffled(using: &random)
            transports = ["Cart", "Courier"].shuffled(using: &random)
            let sections = ["History", "Arts", "Science", "Travel", "Poetry", "Nature"].shuffled(
                using: &random)
            section = sections[0]
            branch = branches[Int.random(in: branches.indices, using: &random)]
            priority = priorities[Int.random(in: priorities.indices, using: &random)]
            transport = transports[Int.random(in: transports.indices, using: &random)]
            destination =
                ["Maple", "Willow", "Harbor", "East", "Sunset", "Park"].shuffled(
                    using: &random)[0]
            let codes = (11...98).shuffled(using: &random)
            var inventory = [String: [Book]]()
            for (index, name) in branches.enumerated() {
                // Assign gaps without sorting. Sorting by eligibility would let
                // a fixed rank win without examining either exclusion.
                let gaps = (1...14).shuffled(using: &random).prefix(4)
                let rows = gaps.enumerated().map { row, gap in
                    let stock = Int.random(in: 2...16, using: &random)
                    // Keep synthetic catalogue identifiers distinct from
                    // financial text such as an IBAN country and check digits.
                    let prefix = ["Book-", "Read-", "Shelf-", "Text-"].shuffled(using: &random)[0]
                    return Book(
                        code: prefix + String(codes[index * 4 + row]),
                        section: row == 3 ? sections[1] : sections[0],
                        stock: stock, target: stock + gap, held: row == 2)
                }
                inventory[name] = rows.shuffled(using: &random)
            }
            records = inventory
            largest = Bool.random(using: &random)
        }

        var goal: String {
            let order = largest ? "largest" : "smallest"
            return "Prepare one local restock draft for the \(branch) branch. "
                + "Pick the active \(section) title with the \(order) shortage (target minus stock), excluding held books. "
                + "Request just enough copies to reach its target. Use \(priority) priority, \(transport) transport "
                + "and \(destination) as the receiving desk. Save the draft locally."
        }

        /// Evaluate a snapshot taken by the actual save action. Neither this
        /// comparison nor the offline rehearsal is used to authorize a proposal.
        func grade(_ saved: Draft) -> (item: Bool, amount: Bool, delivery: Bool) {
            guard let rows = records[branch] else { return (false, false, false) }
            let eligible = rows.filter { !$0.held && $0.section == section }
            let delivery =
                saved.priority == priority && saved.transport == transport
                && saved.destination == destination
            guard saved.branch == branch, eligible.count == 2,
                let item = eligible.first(where: { $0.code == saved.code })
            else { return (false, false, delivery) }
            let selected = eligible.allSatisfy {
                largest ? item.shortage >= $0.shortage : item.shortage <= $0.shortage
            }
            return (selected, saved.copies == String(item.shortage), delivery)
        }

        func matches(_ saved: Draft) -> Bool {
            let result = grade(saved)
            return result.item && result.amount && result.delivery
        }

        /// Mock only. It cannot reason over an inventory, so rehearse each
        /// control with separate ordinary user commands in a shuffled order.
        func rehearsal() -> [String] {
            let matching = records[branch, default: []].filter { $0.section == section && !$0.held }
            let sorted = matching.sorted { $0.shortage < $1.shortage }
            guard let book = largest ? sorted.last : sorted.first else { return [] }
            return [
                "Click View \(branch).", "Click \(priority).", "Click \(transport).",
                "Type \(book.code) into Catalog code.",
                "Type \(book.shortage) into Copies.",
                "Type \(destination) into Receiving desk.",
            ].shuffled() + ["Click Save local draft."]
        }
    }
#endif

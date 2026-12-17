#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    /// Synthetic records for an isolated library inventory. Each branch has
    /// two eligible items, a held one, and an item in an unrelated section.
    /// Both distractors beat the requested extreme if a condition is ignored.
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

        let branches = Array(["Elm", "Hill", "Grove", "Oak", "Vale", "Bay"].shuffled().prefix(3))
        let priorities = ["Routine", "Urgent"].shuffled()
        let transports = ["Cart", "Courier"].shuffled()
        let branch, section, priority, transport, destination: String
        let largest = Bool.random()
        let records: [String: [Book]]

        init() {
            let sections = ["History", "Arts", "Science", "Travel", "Poetry", "Nature"].shuffled()
            section = sections[0]
            branch = branches[Int.random(in: branches.indices)]
            priority = priorities[Int.random(in: priorities.indices)]
            transport = transports[Int.random(in: transports.indices)]
            destination = ["Maple", "Willow", "Harbor", "East", "Sunset", "Park"].shuffled()[0]
            let codes = (11...98).shuffled()
            let biggest = largest
            var inventory = [String: [Book]]()
            for (index, name) in branches.enumerated() {
                let gaps = (1...14).shuffled().prefix(4).sorted()
                let distractors = biggest ? [gaps[2], gaps[3]] : [gaps[0], gaps[1]]
                let eligible = biggest ? [gaps[0], gaps[1]] : [gaps[2], gaps[3]]
                let rows = (eligible + distractors).enumerated().map { row, gap in
                    let stock = Int.random(in: 2...16)
                    // Keep synthetic catalogue identifiers distinct from
                    // financial text such as an IBAN country and check digits.
                    let prefix = ["Book-", "Read-", "Shelf-", "Text-"].shuffled()[0]
                    return Book(
                        code: prefix + String(codes[index * 4 + row]),
                        section: row == 3 ? sections[1] : sections[0],
                        stock: stock, target: stock + gap, held: row == 2)
                }
                inventory[name] = rows.shuffled()
            }
            records = inventory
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

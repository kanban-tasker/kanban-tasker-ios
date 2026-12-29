import Foundation

@main
struct Checks {
    static func main() {
        let good = "boards-apple://auth/callback?state=abc&ticket=abcdefghijklmnopqrst"
        for bad in [good + "&state=abc", good + "#fragment", good + "&ticket=another",
                    good.replacingOccurrences(of: "abc", with: "xyz"),
                    good.replacingOccurrences(of: "auth", with: "user@auth"),
                    good.replacingOccurrences(of: "callback", with: "callback/")] {
            precondition(ServerLogin.ticket(from: URL(string: bad)!, state: "abc") == nil)
        }
        precondition(ServerLogin.ticket(from: URL(string: good)!, state: "abc") != nil)
        precondition(ServerLogin.validOrigin(URL(string: "https://example.invalid")!))
        for host in ["kanbantasker.app", "api-staging.kanbantasker.app", "Cloud.KanbanTasker.APP.:443",
                     "johnsontech.co", "billing.johnsontech.co.", "qa.sub.JohnsonTech.Co:8443"] {
            precondition(!ServerLogin.validOrigin(URL(string: "https://" + host)!))
        }
        for host in ["mykanbantasker.app", "myjohnsontech.co", "kanbantasker.app.example.invalid:8443"] {
            precondition(ServerLogin.validOrigin(URL(string: "https://" + host)!))
        }
        precondition(!ServerLogin.validOrigin(URL(string: "https://example.invalid/other")!))
        precondition(!ServerLogin.validOrigin(URL(string: "http://example.invalid")!))
        precondition(!ServerBillingPolicy.unmetered(enabled: nil, status: nil))
        precondition(!ServerBillingPolicy.consistent(enabled: true, status: "disabled"))
        precondition(!ServerBillingPolicy.consistent(enabled: false, status: "active"))
        precondition(ServerBillingPolicy.unmetered(enabled: false, status: "disabled"))
        precondition(ServerBillingPolicy.consistent(enabled: true, status: "active"))
        print("Origin, callback, state and server billing policy passed")
    }
}

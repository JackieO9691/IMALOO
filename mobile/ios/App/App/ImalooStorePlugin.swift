import Foundation
import StoreKit
import UIKit
import Capacitor

/// The app's main screen, with the IMALOO shop part added.
class MainViewController: CAPBridgeViewController {
    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(ImalooStorePlugin())
    }
}

/// Buying plans with an Apple account. This only talks to Apple and hands the
/// signed purchase to the page; our server checks the signature and decides.
/// A purchase is finished only after the server has it, so none can be lost.
@objc(ImalooStorePlugin)
public class ImalooStorePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "ImalooStorePlugin"
    public let jsName = "ImalooStore"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "products", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "purchase", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "current", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "restore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "finish", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "manage", returnType: CAPPluginReturnPromise)
    ]

    private var updates: Task<Void, Never>?

    override public func load() {
        // Apple asks every app to listen from launch. Renewals and approvals that
        // arrive here stay unfinished until the page sends them to our server.
        updates = Task.detached { for await _ in Transaction.updates {} }
    }

    deinit { updates?.cancel() }

    @objc func products(_ call: CAPPluginCall) {
        let ids = call.getArray("ids", String.self) ?? []
        Task {
            do {
                let found = try await Product.products(for: ids)
                call.resolve(["products": found.map { ["id": $0.id, "price": $0.displayPrice] }])
            } catch {
                call.reject("products_failed")
            }
        }
    }

    @objc func purchase(_ call: CAPPluginCall) {
        guard let id = call.getString("id"), let token = UUID(uuidString: call.getString("token") ?? "") else {
            call.reject("bad_request")
            return
        }
        Task { @MainActor in
            do {
                guard let product = try await Product.products(for: [id]).first else {
                    call.reject("no_product")
                    return
                }
                switch try await product.purchase(options: [.appAccountToken(token)]) {
                case .success(let result):
                    guard case .verified(let transaction) = result else {
                        call.reject("not_verified")
                        return
                    }
                    call.resolve(["status": "purchased", "purchase": Self.row(transaction, result.jwsRepresentation)])
                case .userCancelled:
                    call.resolve(["status": "cancelled"])
                case .pending:
                    call.resolve(["status": "pending"])
                @unknown default:
                    call.reject("purchase_failed")
                }
            } catch {
                call.reject("purchase_failed")
            }
        }
    }

    @objc func current(_ call: CAPPluginCall) {
        Task { call.resolve(["purchases": await Self.running()]) }
    }

    @objc func restore(_ call: CAPPluginCall) {
        Task {
            do {
                try await AppStore.sync()
                call.resolve(["purchases": await Self.running()])
            } catch {
                call.reject("restore_failed")
            }
        }
    }

    @objc func finish(_ call: CAPPluginCall) {
        let id = call.getString("id") ?? ""
        Task {
            for await result in Transaction.unfinished {
                if case .verified(let transaction) = result, String(transaction.id) == id {
                    await transaction.finish()
                }
            }
            call.resolve()
        }
    }

    @objc func manage(_ call: CAPPluginCall) {
        Task { @MainActor in
            guard let scene = self.bridge?.viewController?.view.window?.windowScene else {
                call.reject("no_window")
                return
            }
            do {
                try await AppStore.showManageSubscriptions(in: scene)
                call.resolve()
            } catch {
                call.reject("manage_failed")
            }
        }
    }

    private static func row(_ transaction: Transaction, _ jws: String) -> [String: String] {
        return ["id": String(transaction.id), "jws": jws]
    }

    /// Plans running now, plus anything our server has not been told about yet.
    private static func running() async -> [[String: String]] {
        var seen = Set<UInt64>()
        var list: [[String: String]] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, seen.insert(t.id).inserted { list.append(row(t, result.jwsRepresentation)) }
        }
        for await result in Transaction.unfinished {
            if case .verified(let t) = result, seen.insert(t.id).inserted { list.append(row(t, result.jwsRepresentation)) }
        }
        return list
    }
}

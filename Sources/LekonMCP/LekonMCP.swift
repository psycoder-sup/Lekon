import Foundation
import LekonCore
import MCP

@main
struct LekonMCP {
    static func main() async {
        do {
            let adapter = LekonAdapter()
            let server = Server(
                name: "Lekon", version: EnclosingBundle.current?.version ?? "0.0.0-dev",
                instructions: "Lekon stores the user's GTD system. Capture freely into inbox, clarify deliberately, and commit to today only with the user's explicit intention. Read lekon://projects and lekon://contexts before assigning projects or tags. Dates are resolved by Lekon in the user's local timezone.",
                capabilities: .init(resources: .init(), tools: .init()),
                configuration: .strict
            )
            await server.withMethodHandler(ListTools.self) { _ in .init(tools: ToolCatalog.tools) }
            await server.withMethodHandler(CallTool.self) { parameters in await adapter.call(parameters) }
            await server.withMethodHandler(ListResources.self) { _ in
                .init(resources: [
                    Resource(name: "Projects", uri: "lekon://projects", description: "Active projects with ids and titles. Use a project id when clarifying or updating tasks.", mimeType: "application/json"),
                    Resource(name: "Contexts", uri: "lekon://contexts", description: "Active context ids and labels. Task tags refer to these contexts; use ids or exact labels.", mimeType: "application/json"),
                ])
            }
            await server.withMethodHandler(ReadResource.self) { parameters in try await adapter.readResource(parameters.uri) }
            try await server.start(transport: ExperimentalCapabilityStrippingTransport()) { clientInfo, _ in
                try await adapter.initialize(clientName: clientInfo.name)
            }
            await server.waitUntilCompleted()
            await server.stop()
        } catch {
            FileHandle.standardError.write(Data("Lekon MCP could not start: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

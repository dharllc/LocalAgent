import GRDB

/// The database schema, as versioned migrations. A released migration is never edited;
/// schema changes are new migrations. See docs/spec/privacy-and-storage.md.
enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            // Identifiers are 16-byte UUID blobs. Dates are REAL seconds since
            // 2001-01-01 UTC (`Date.timeIntervalSinceReferenceDate`), which round-trips a
            // `Date` exactly and sorts chronologically.
            try db.create(table: "chats") { table in
                table.primaryKey("id", .blob)
                table.column("title", .text).notNull()
                table.column("created_at", .double).notNull()
                table.column("updated_at", .double).notNull()
                table.column("session_type", .text).notNull()
                table.column("model_ref", .text)
                table.column("system_prompt", .text).notNull()
                table.column("settings_json", .text).notNull()
                table.column("working_dir", .text)
            }
            try db.create(index: "chats_on_updated_at", on: "chats", columns: ["updated_at"])

            try db.create(table: "messages") { table in
                table.primaryKey("id", .blob)
                table.column("chat_id", .blob).notNull().references("chats", onDelete: .cascade)
                table.column("seq", .integer).notNull()
                table.column("role", .text).notNull()
                table.column("content", .text).notNull()
                table.column("thinking", .text).notNull()
                table.column("status", .text).notNull()
                table.column("error_description", .text)
                table.column("created_at", .double).notNull()
                // Points at `generations.id`, deliberately without a foreign key: deleting
                // analytics must not touch messages, and `generations` must not be tied
                // to chats in either direction.
                table.column("generation_id", .blob)
                table.uniqueKey(["chat_id", "seq"])
            }

            // The columns in docs/spec/analytics.md, up to `app_version`; the five after it
            // are added by `generations-counts-and-origin` below. No chat reference and no
            // text derived from a conversation: an anonymous chat writes rows here.
            try db.create(table: "generations") { table in
                table.primaryKey("id", .blob)
                table.column("created_at", .double).notNull()
                table.column("model_ref", .text).notNull()
                table.column("engine_version", .text).notNull()
                table.column("quantization", .text)
                table.column("anonymous", .boolean).notNull()
                table.column("prompt_tokens", .integer).notNull()
                table.column("prompt_tokens_cached", .integer).notNull()
                table.column("output_tokens", .integer).notNull()
                table.column("load_ms", .double)
                table.column("ttft_ms", .double)
                table.column("prompt_ms", .double)
                table.column("generation_ms", .double).notNull()
                table.column("prompt_tps", .double)
                table.column("generation_tps", .double)
                table.column("peak_memory_bytes", .integer)
                table.column("stop_reason", .text).notNull()
                table.column("context_window", .integer)
                table.column("app_version", .text).notNull()
            }
            try db.create(index: "generations_on_model_ref", on: "generations", columns: ["model_ref"])
            try db.create(index: "generations_on_created_at", on: "generations", columns: ["created_at"])
        }
        // Where a chat's history was trimmed to fit the context window: the first message
        // still sent to the model. It names a message of the same chat and holds no text.
        // Deliberately without a foreign key: regenerate and edit-and-resend delete
        // messages, and the app moves a marker that points at a deleted one.
        migrator.registerMigration("context-trim-marker") { db in
            try db.alter(table: "chats") { table in
                table.add(column: "context_start_message_id", .blob)
            }
        }
        // M2 generation settings. Named for what it adds, not numbered: migrations are
        // identified by name, and each M2 feature adds its own.
        migrator.registerMigration("m2-generation-settings") { db in
            // What the user saved for a model: one row per `ModelRef.settingsKey`, holding a
            // `ModelSettings` as JSON. No reference to a chat. The key is the table's only
            // index, so the rows are stored in it directly.
            try db.create(table: "model_settings", options: .withoutRowID) { table in
                table.primaryKey("model_key", .text)
                table.column("settings_json", .text).notNull()
            }
            // "No system prompt in this chat", which an empty `system_prompt` cannot say:
            // empty means "use the default one".
            try db.alter(table: "chats") { table in
                table.add(column: "system_prompt_off", .boolean).notNull().defaults(to: false)
            }
        }
        // M3: what a message carries besides its text. An assistant message's tool calls and
        // a `.tool` message's result, each as JSON text in the form `ToolStorage` defines.
        // NULL means "none", which is what every message written before this reads as.
        migrator.registerMigration("m3-message-tools") { db in
            try db.alter(table: "messages") { table in
                table.add(column: "tool_calls_json", .text)
                table.add(column: "tool_result_json", .text)
            }
        }
        // M3: "always allow" per working folder. A folder set to "ask" has no row, so the
        // table names only the folders the user granted. No reference to a chat. The path is
        // the table's only index, so the rows are stored in it directly.
        migrator.registerMigration("m3-folder-permissions") { db in
            try db.create(table: "folder_permissions", options: .withoutRowID) { table in
                table.primaryKey("working_dir", .text)
                table.column("mode", .text).notNull()
            }
        }
        // "Chat with tools" and "coding agent" became one type, "agent". Chats saved as
        // either are agent chats. Nothing else about them changes.
        migrator.registerMigration("one-agent-session-type") { db in
            // Written out, not taken from `SessionType`: a migration says what it did when
            // it was released, whatever the names become later.
            try db.execute(
                sql: "UPDATE chats SET session_type = 'agent' WHERE session_type IN ('chat_with_tools', 'coding_agent')"
            )
        }
        // M6: the files attached to a message, each a snapshot taken when it was attached:
        // the file's name (never its path) and its text. `seq` orders a message's
        // attachments. `data` and `media_type` are for attachments that are not text (M7:
        // an image's bytes and their type) and are NULL for a text file or a PDF.
        //
        // The rows belong to their message and are deleted with it by the foreign key, so
        // regenerate, edit-and-resend and deleting a chat need no deletion of their own.
        // The key runs from an attachment to its message and so on to the chat; nothing
        // here refers to `generations`. Inside the database, not beside it, so that
        // `secure_delete` and `VACUUM` cover an attachment exactly as they cover a message.
        migrator.registerMigration("m6-message-attachments") { db in
            try db.create(table: "message_attachments") { table in
                table.primaryKey("id", .blob)
                table.column("message_id", .blob).notNull().references("messages", onDelete: .cascade)
                table.column("seq", .integer).notNull()
                table.column("kind", .text).notNull()
                table.column("file_name", .text).notNull()
                table.column("text", .text).notNull()
                table.column("data", .blob)
                table.column("media_type", .text)
                table.column("byte_count", .integer).notNull()
                table.uniqueKey(["message_id", "seq"])
            }
        }
        // M5: "always allow" per tool of an MCP server. A tool set to "ask" has no row, as in
        // `folder_permissions`. No reference to a chat. The servers themselves are not in the
        // database: they are in the file `mcp.json`, and `server_id` is the identifier a
        // server's name gives (`MCPServerIdentity`). Removing a server deletes its rows here.
        // The server and the tool's name are the table's only index, so the rows are stored
        // in it directly. M5's migrations come after M6's because M6 was built first, and all of
        // these come after `one-agent-session-type`, which was released first: a database the
        // released app wrote has that migration and none of these.
        migrator.registerMigration("m5-mcp-tool-permissions") { db in
            try db.create(table: "mcp_tool_permissions", options: .withoutRowID) { table in
                table.column("server_id", .blob).notNull()
                table.column("tool_name", .text).notNull()
                table.column("mode", .text).notNull()
                table.primaryKey(["server_id", "tool_name"])
            }
        }
        // M5: the MCP servers switched on in a chat, as JSON text: each one's identifier and
        // its name at the time. NULL means the choice has not been made, which is what every
        // chat written before this reads as. `[]` means it was made and is "none". The
        // identifiers are plain values, not foreign keys: a chat keeps naming a server that
        // has since been removed.
        migrator.registerMigration("m5-chat-servers") { db in
            try db.alter(table: "chats") { table in
                table.add(column: "mcp_servers_json", .text)
            }
        }
        // Metrics for tools, images and quick ask: four counts and one fixed word on each
        // response's row. This is the only migration after the first that touches
        // `generations`, and it is held to the same rule (AGENTS.md, hard rule 4): the new
        // columns say how many, and where the response was asked for, and nothing else.
        // None names a tool, a server, a file, a folder or a chat, none holds text from a
        // conversation, and none is a key to another table.
        //
        // Rows written before this read as 0 and `window`. For those rows the values were
        // not measured; see docs/spec/analytics.md.
        migrator.registerMigration("generations-counts-and-origin") { db in
            try db.alter(table: "generations") { table in
                table.add(column: "tools_offered", .integer).notNull().defaults(to: 0)
                table.add(column: "tool_calls", .integer).notNull().defaults(to: 0)
                table.add(column: "tool_calls_rejected", .integer).notNull().defaults(to: 0)
                table.add(column: "images", .integer).notNull().defaults(to: 0)
                // `GenerationOrigin.window`, written out: a migration does not change when
                // the code around it does.
                table.add(column: "origin", .text).notNull().defaults(to: "window")
            }
        }
        // One row per tool call, in both privacy modes, for the dashboard's Tools section.
        // It is held to the rule `generations` is held to (AGENTS.md, hard rules 3 and 4):
        // `kind` is one of the six built-in tool names, `mcp` for any tool of any server, or
        // `unknown`; `outcome` is one of five fixed words; the rest is a time, a duration,
        // a flag and the app's version. Never a server's name, a server tool's name, an
        // argument, a path or a command, and no reference to a chat, a message or a
        // `generations` row: no key in either direction. The row's own identifier is the
        // table's only index, so the rows are stored in it directly; the dashboard reads
        // every row and needs no other.
        migrator.registerMigration("tool-runs") { db in
            try db.create(table: "tool_runs", options: .withoutRowID) { table in
                table.primaryKey("id", .blob)
                table.column("created_at", .double).notNull()
                table.column("kind", .text).notNull()
                table.column("duration_ms", .double)
                table.column("outcome", .text).notNull()
                table.column("anonymous", .boolean).notNull()
                table.column("app_version", .text).notNull()
            }
        }
        // Whether the user has hidden a picture the image tool made, so that its row shows a
        // gray box instead. A flag on the image's own row, so it goes when the image does.
        // Every row written before this, and every attachment of a user's, reads as shown.
        migrator.registerMigration("hidden-images") { db in
            try db.alter(table: "message_attachments") { table in
                table.add(column: "hidden", .boolean).notNull().defaults(to: false)
            }
        }
        return migrator
    }
}

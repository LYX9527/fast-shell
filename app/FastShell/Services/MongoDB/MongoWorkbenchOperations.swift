import Foundation

extension MongoWorkbenchSession {
    func insertDocument(jsonText: String) async -> Bool {
        guard let conn = requireConnection(), let collection = selectedCollection else { return false }
        errorMessage = nil
        do {
            guard let data = jsonText.data(using: .utf8),
                  let docObj = try? JSONSerialization.jsonObject(with: data),
                  docObj is [String: Any] else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("待插入的文档必须是合法的 JSON / EJSON 对象。"))
            }
            _ = try await MongoDaemonPool.shared.execute(
                op: "insertOne",
                conn: conn,
                params: [
                    "db": selectedDatabase,
                    "collection": collection,
                    "document": docObj
                ]
            )
            statusBanner = WorkbenchLocalization.string("已成功插入 1 条文档。")
            await loadCollections(for: selectedDatabase, autoSelectFirst: false)
            await runFind(resetPaging: false)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func updateDocument(originalRow: MongoDocumentRow, updatedJSON: String) async -> Bool {
        guard let conn = requireConnection(), let collection = selectedCollection else { return false }
        errorMessage = nil
        do {
            guard !originalRow.idRawJSON.isEmpty,
                  let idData = originalRow.idRawJSON.data(using: .utf8),
                  let idObj = try? JSONSerialization.jsonObject(with: idData, options: [.fragmentsAllowed]) else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("当前文档缺少可定位的 _id 字段，无法内联更新。"))
            }
            guard let docData = updatedJSON.data(using: .utf8),
                  let replacementObj = try? JSONSerialization.jsonObject(with: docData),
                  replacementObj is [String: Any] else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("编辑后的文档必须是合法的 JSON / EJSON 对象。"))
            }
            _ = try await MongoDaemonPool.shared.execute(
                op: "updateOne",
                conn: conn,
                params: [
                    "db": selectedDatabase,
                    "collection": collection,
                    "filter": ["_id": idObj],
                    "replacement": replacementObj
                ]
            )
            statusBanner = WorkbenchLocalization.string("文档已保存更新。")
            await runFind(resetPaging: false)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func deleteDocument(_ row: MongoDocumentRow) async {
        guard let conn = requireConnection(), let collection = selectedCollection else { return }
        errorMessage = nil
        do {
            guard !row.idRawJSON.isEmpty,
                  let idData = row.idRawJSON.data(using: .utf8),
                  let idObj = try? JSONSerialization.jsonObject(with: idData, options: [.fragmentsAllowed]) else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("当前文档缺少 _id 字段，无法执行单文档删除。"))
            }
            _ = try await MongoDaemonPool.shared.execute(
                op: "deleteOne",
                conn: conn,
                params: [
                    "db": selectedDatabase,
                    "collection": collection,
                    "filter": ["_id": idObj]
                ]
            )
            statusBanner = WorkbenchLocalization.string("已删除文档 \(row.idDisplay)。")
            await loadCollections(for: selectedDatabase, autoSelectFirst: false)
            await runFind(resetPaging: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func runAggregation() async {
        guard let conn = requireConnection(), let collection = selectedCollection else { return }
        errorMessage = nil
        setRunningAggregation(true)
        defer { setRunningAggregation(false) }

        do {
            let activeStages = pipelineStages.filter(\.enabled)
            let stageObjects = try activeStages.map { try $0.stageJSONObject() }
            let raw = try await MongoDaemonPool.shared.execute(
                op: "aggregate",
                conn: conn,
                params: [
                    "db": selectedDatabase,
                    "collection": collection,
                    "pipeline": stageObjects,
                    "explainStages": true,
                    "limit": 200
                ]
            )
            guard let dict = raw as? [String: Any] else { return }
            let rawDocs = (dict["documents"] as? [Any]) ?? []
            let docs = rawDocs.enumerated().map { idx, obj in
                MongoJSONHelper.buildDocumentRow(from: obj, index: idx)
            }
            let cols = (dict["columns"] as? [String]) ?? []

            let rawStages = (dict["stages"] as? [[String: Any]]) ?? []
            let metrics = rawStages.map { item in
                let samples = ((item["sample"] as? [Any]) ?? []).compactMap { sampleObj -> String? in
                    guard let d = try? JSONSerialization.data(withJSONObject: sampleObj, options: [.prettyPrinted, .sortedKeys]) else {
                        return nil
                    }
                    return String(decoding: d, as: UTF8.self)
                }
                return MongoAggregateStageMetric(
                    index: (item["index"] as? Int) ?? 0,
                    stage: (item["stage"] as? String) ?? "",
                    count: MongoJSONHelper.int64(item["count"]),
                    durationMs: MongoJSONHelper.int64(item["durationMs"]),
                    samplePrettyJSONs: samples
                )
            }
            applyAggregationOutput(documents: docs, columns: cols, metrics: metrics)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func reloadIndexes() async {
        guard let conn = requireConnection(), let collection = selectedCollection else { return }
        setLoadingIndexes(true)
        defer { setLoadingIndexes(false) }
        do {
            let raw = try await MongoDaemonPool.shared.execute(
                op: "listIndexes",
                conn: conn,
                params: ["db": selectedDatabase, "collection": collection]
            )
            guard let dict = raw as? [String: Any],
                  let arr = dict["indexes"] as? [[String: Any]] else { return }
            let parsed = arr.map { item in
                let keyJSON: String
                if let keyObj = item["key"],
                   let data = try? JSONSerialization.data(withJSONObject: keyObj, options: [.sortedKeys]) {
                    keyJSON = String(decoding: data, as: UTF8.self)
                } else {
                    keyJSON = "{}"
                }
                let ttlVal: Int64? = item["expireAfterSeconds"] != nil ? MongoJSONHelper.int64(item["expireAfterSeconds"]) : nil
                return MongoIndexItem(
                    name: (item["name"] as? String) ?? "",
                    keyJSON: keyJSON,
                    unique: (item["unique"] as? Bool) ?? false,
                    sparse: (item["sparse"] as? Bool) ?? false,
                    expireAfterSeconds: ttlVal,
                    version: MongoJSONHelper.int64(item["v"])
                )
            }
            applyIndexes(parsed)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func createIndex(keysJSON: String, name: String, unique: Bool, sparse: Bool, ttlSeconds: Int64?) async -> Bool {
        guard let conn = requireConnection(), let collection = selectedCollection else { return false }
        errorMessage = nil
        do {
            guard let keysObj = try MongoJSONHelper.validateJSONObjectOrEmpty(keysJSON, fieldName: "Index Keys") else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("索引键不能为空，请填写如 { \"email\": 1 }。"))
            }
            var params: [String: Any] = [
                "db": selectedDatabase,
                "collection": collection,
                "keys": keysObj,
                "unique": unique,
                "sparse": sparse
            ]
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty { params["name"] = trimmedName }
            if let ttlSeconds, ttlSeconds >= 0 { params["expireAfterSeconds"] = ttlSeconds }

            _ = try await MongoDaemonPool.shared.execute(op: "createIndex", conn: conn, params: params)
            statusBanner = WorkbenchLocalization.string("索引创建成功。")
            await reloadIndexes()
            await loadCollections(for: selectedDatabase, autoSelectFirst: false)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func dropIndex(name: String) async {
        guard let conn = requireConnection(), let collection = selectedCollection else { return }
        errorMessage = nil
        do {
            _ = try await MongoDaemonPool.shared.execute(
                op: "dropIndex",
                conn: conn,
                params: ["db": selectedDatabase, "collection": collection, "name": name]
            )
            statusBanner = WorkbenchLocalization.string("已删除索引 \(name)。")
            await reloadIndexes()
            await loadCollections(for: selectedDatabase, autoSelectFirst: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func executeRunCommand() async {
        guard let conn = requireConnection() else { return }
        errorMessage = nil
        setBusy(true)
        defer { setBusy(false) }
        do {
            guard let cmdObj = try MongoJSONHelper.validateJSONObjectOrEmpty(commandText, fieldName: "Command") else {
                throw MongoClientError.invalidJSON(WorkbenchLocalization.string("请输入非空命令对象，例如 { \"dbStats\": 1 }。"))
            }
            let result = try await MongoDaemonPool.shared.execute(
                op: "runCommand",
                conn: conn,
                params: ["db": selectedDatabase, "command": cmdObj]
            )
            if JSONSerialization.isValidJSONObject(result),
               let pretty = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                applyCommandOutput(String(decoding: pretty, as: UTF8.self))
            } else {
                applyCommandOutput("\(result)")
            }
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }
}

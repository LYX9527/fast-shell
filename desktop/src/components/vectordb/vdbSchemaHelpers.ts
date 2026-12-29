export const VDB_ENGINE_TITLES: Record<string, string> = {
  milvus: "Milvus",
  qdrant: "Qdrant",
  weaviate: "Weaviate",
  pgvector: "pgvector",
  elasticsearch: "Elasticsearch",
  chroma: "Chroma",
  pinecone: "Pinecone",
};

export const VDB_METRIC_CHOICES: Record<
  string,
  { value: string; label: string }[]
> = {
  milvus: [
    { value: "COSINE", label: "COSINE" },
    { value: "L2", label: "L2 (Euclid)" },
    { value: "IP", label: "IP (Inner Product)" },
  ],
  qdrant: [
    { value: "Cosine", label: "Cosine" },
    { value: "Euclid", label: "Euclid" },
    { value: "Dot", label: "Dot" },
  ],
  pgvector: [
    { value: "COSINE", label: "Cosine (<=>)" },
    { value: "L2", label: "L2 (<->)" },
    { value: "IP", label: "Inner Product (<#>)" },
  ],
  elasticsearch: [
    { value: "cosine", label: "cosine" },
    { value: "l2_norm", label: "l2_norm" },
    { value: "dot_product", label: "dot_product" },
  ],
  weaviate: [
    { value: "cosine", label: "cosine" },
    { value: "l2-squared", label: "l2-squared" },
    { value: "dot", label: "dot" },
  ],
  chroma: [
    { value: "cosine", label: "cosine" },
    { value: "l2", label: "l2" },
    { value: "ip", label: "ip" },
  ],
  pinecone: [
    { value: "cosine", label: "cosine" },
    { value: "euclidean", label: "euclidean" },
    { value: "dotproduct", label: "dotproduct" },
  ],
};

export interface VectorSchemaFieldInfo {
  name: string;
  type: string;
  pk?: boolean;
  autoId?: boolean;
  dimension?: number;
}

export interface VectorIndexInfo {
  field: string;
  indexType: string;
  metricType: string;
}

export interface VectorPointRecord {
  id: string;
  score?: number;
  payloadJson: string;
  vectorPreview: string;
  vector?: number[];
}

export interface VectorInspectedCollection {
  name: string;
  dimension?: number;
  distance: string;
  count?: number;
  status: string;
  primaryField: string;
  vectorField: string;
  namedVectors?: string[];
  namedVectorDims?: Record<string, number>;
  fields?: VectorSchemaFieldInfo[];
  indexes?: VectorIndexInfo[];
  rawDescribe?: Record<string, unknown> | null;
  selectedPoint?: VectorPointRecord | null;
}

export interface ParsedDescribeMeta {
  dimension?: number;
  distance?: string;
  count?: number;
  status?: string;
  primaryField?: string;
  vectorField?: string;
  namedVectors?: string[];
  namedVectorDims?: Record<string, number>;
  fields: VectorSchemaFieldInfo[];
  indexes: VectorIndexInfo[];
  raw: Record<string, unknown>;
}

/**
 * Safely extracts a full float vector from `pt.vector`, or from `pt.vectorPreview` ONLY if
 * the preview is NOT truncated (`…` / `...`) and parses cleanly as a finite number array.
 */
export function extractSafePointVector(pt: VectorPointRecord): number[] | null {
  if (
    Array.isArray(pt.vector) &&
    pt.vector.length > 0 &&
    pt.vector.every((v) => typeof v === "number" && Number.isFinite(v))
  ) {
    return pt.vector;
  }
  const prev = (pt.vectorPreview || "").trim();
  if (
    prev.startsWith("[") &&
    prev.endsWith("]") &&
    !prev.includes("…") &&
    !prev.includes("...")
  ) {
    try {
      const parsed = JSON.parse(prev) as unknown;
      if (
        Array.isArray(parsed) &&
        parsed.length > 0 &&
        parsed.every((v) => typeof v === "number" && Number.isFinite(v))
      ) {
        return parsed as number[];
      }
    } catch {
      return null;
    }
  }
  return null;
}

/** Generates a full `dim`-dimensional unit-normalized random float vector (`||v|| = 1`). */
export function generateUnitNormalizedVector(dim: number): number[] {
  const safeDim = Math.max(1, Math.min(32768, Math.floor(dim) || 4));
  const raw = new Float64Array(safeDim);
  let sumSq = 0;
  for (let i = 0; i < safeDim; i++) {
    const v = Math.random() * 2 - 1;
    raw[i] = v;
    sumSq += v * v;
  }
  const norm = sumSq > 1e-12 ? Math.sqrt(sumSq) : 1;
  const out: number[] = new Array(safeDim);
  for (let i = 0; i < safeDim; i++) {
    out[i] = Number((raw[i] / norm).toFixed(6));
  }
  return out;
}

export function buildVectorTemplateJson(
  engineKey: string,
  dim: number,
  randomUnit = false,
  vectorField?: string
): string {
  const safeDim = Math.max(1, Math.min(32768, Math.floor(dim) || 4));
  const nums = randomUnit
    ? generateUnitNormalizedVector(safeDim)
    : (() => {
        const inv = Number((1 / Math.sqrt(safeDim)).toFixed(6));
        return Array.from({ length: safeDim }, () => inv);
      })();
  const vecStr = `[${nums.join(", ")}]`;
  if (engineKey === "qdrant") {
    return `[\n  {\n    "id": 1,\n    "vector": ${vecStr},\n    "payload": {\n      "text": "sample"\n    }\n  }\n]`;
  }
  if (engineKey === "elasticsearch") {
    const vf = vectorField || "embedding";
    return `[\n  {\n    "_id": "doc-1",\n    "text": "sample",\n    "${vf}": ${vecStr}\n  }\n]`;
  }
  if (engineKey === "weaviate") {
    return `{\n  "properties": {\n    "text": "sample"\n  },\n  "vector": ${vecStr}\n}`;
  }
  if (engineKey === "chroma") {
    return `[\n  {\n    "id": "doc-1",\n    "embedding": ${vecStr},\n    "document": "sample",\n    "metadata": {\n      "source": "fastshell"\n    }\n  }\n]`;
  }
  if (engineKey === "pinecone") {
    return `[\n  {\n    "id": "vec-1",\n    "values": ${vecStr},\n    "metadata": {\n      "text": "sample"\n    }\n  }\n]`;
  }
  const vf = vectorField || "vector";
  return `[\n  {\n    "${vf}": ${vecStr},\n    "text": "sample"\n  }\n]`;
}

/** Counts float dimensions in either a raw vector array `[0.1, ...]` or an entity JSON containing `vector` / `embedding`. */
export function inspectJsonVectorDimensions(
  jsonText: string,
  preferredField?: string
): number | null {
  const trimmed = jsonText.trim();
  if (!trimmed) return null;
  try {
    const parsed = JSON.parse(trimmed) as unknown;
    if (
      Array.isArray(parsed) &&
      parsed.length > 0 &&
      typeof parsed[0] === "number"
    ) {
      return parsed.length;
    }
    const firstObj: Record<string, unknown> | null = Array.isArray(parsed)
      ? typeof parsed[0] === "object" && parsed[0] !== null
        ? (parsed[0] as Record<string, unknown>)
        : null
      : typeof parsed === "object" && parsed !== null
      ? (parsed as Record<string, unknown>)
      : null;
    if (!firstObj) return null;
    const targetObj =
      Array.isArray(firstObj.points) &&
      firstObj.points.length > 0 &&
      typeof firstObj.points[0] === "object" &&
      firstObj.points[0] !== null
        ? (firstObj.points[0] as Record<string, unknown>)
        : Array.isArray(firstObj.data) &&
          firstObj.data.length > 0 &&
          typeof firstObj.data[0] === "object" &&
          firstObj.data[0] !== null
        ? (firstObj.data[0] as Record<string, unknown>)
        : firstObj;

    const candidateKeys = [
      preferredField,
      "vector",
      "embedding",
      "vectors",
    ].filter((x): x is string => Boolean(x));
    for (const k of candidateKeys) {
      const val = targetObj[k];
      if (Array.isArray(val) && val.every((n) => typeof n === "number")) {
        return val.length;
      }
    }
    for (const val of Object.values(targetObj)) {
      if (
        Array.isArray(val) &&
        val.length > 0 &&
        val.every((n) => typeof n === "number")
      ) {
        return val.length;
      }
    }
  } catch {
    const nums = trimmed.match(/-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g);
    if (!trimmed.startsWith("{") && nums) return nums.length;
  }
  return null;
}

export function parseDescribePayload(
  engineKey: string,
  raw: Record<string, unknown>,
  colName: string
): ParsedDescribeMeta {
  const fields: VectorSchemaFieldInfo[] = [];
  const indexes: VectorIndexInfo[] = [];
  let dimension: number | undefined;
  let distance: string | undefined;
  let count: number | undefined;
  let status: string | undefined;
  let primaryField: string | undefined;
  let vectorField: string | undefined;
  let namedVectors: string[] | undefined;
  let namedVectorDims: Record<string, number> | undefined;

  if (engineKey === "qdrant") {
    const res = (raw.result as Record<string, unknown>) || raw;
    if (typeof res.points_count === "number") count = res.points_count;
    if (typeof res.status === "string") status = res.status;
    const cfg = (res.config as Record<string, unknown>) || {};
    const params = (cfg.params as Record<string, unknown>) || {};
    const vecs = params.vectors as Record<string, unknown> | undefined;
    primaryField = "id";
    if (vecs) {
      if (typeof vecs.size === "number") {
        dimension = vecs.size;
        distance = String(vecs.distance || "Cosine");
        vectorField = "vector";
        fields.push(
          { name: "id", type: "PointId (u64 / UUID)", pk: true },
          { name: "vector", type: "FloatVector", dimension }
        );
        indexes.push({
          field: "vector",
          indexType: "HNSW",
          metricType: distance,
        });
      } else {
        const names: string[] = [];
        const dimsMap: Record<string, number> = {};
        fields.push({ name: "id", type: "PointId (u64 / UUID)", pk: true });
        for (const [vName, vSpec] of Object.entries(vecs)) {
          if (typeof vSpec === "object" && vSpec !== null) {
            const sp = vSpec as Record<string, unknown>;
            const sz = typeof sp.size === "number" ? sp.size : undefined;
            const dist = String(sp.distance || "Cosine");
            names.push(vName);
            if (sz) dimsMap[vName] = sz;
            if (!dimension && sz) dimension = sz;
            if (!distance) distance = dist;
            if (!vectorField) vectorField = vName;
            fields.push({ name: vName, type: "FloatVector", dimension: sz });
            indexes.push({ field: vName, indexType: "HNSW", metricType: dist });
          }
        }
        if (names.length > 0) {
          namedVectors = names;
          namedVectorDims = dimsMap;
        }
      }
    }
    const payloadSchema = res.payload_schema as
      | Record<string, unknown>
      | undefined;
    if (payloadSchema) {
      for (const [pk, pv] of Object.entries(payloadSchema)) {
        const dt =
          typeof pv === "object" && pv !== null
            ? String((pv as Record<string, unknown>).data_type || "Payload")
            : "Payload";
        fields.push({ name: pk, type: dt });
      }
    }
  } else if (engineKey === "milvus") {
    const data = (raw.data as Record<string, unknown>) || raw;
    if (typeof data.load === "string") status = data.load;
    const rawFields = Array.isArray(data.fields) ? data.fields : [];
    for (const f of rawFields) {
      if (typeof f !== "object" || f === null) continue;
      const fo = f as Record<string, unknown>;
      const fname = String(fo.name || "");
      const ftype = String(fo.type || "Unknown");
      const isPk = Boolean(fo.primaryKey);
      const autoId = Boolean(fo.autoId);
      const params = (fo.params as Record<string, unknown>) || {};
      const dimVal = Number(params.dim ?? fo.dimension ?? 0) || undefined;
      if (isPk) primaryField = fname;
      if (dimVal || ftype.toLowerCase().includes("vector")) {
        vectorField = fname;
        if (dimVal) dimension = dimVal;
      }
      fields.push({
        name: fname,
        type: ftype,
        pk: isPk,
        autoId,
        dimension: dimVal,
      });
    }
    const rawIdx = Array.isArray(data.indexes) ? data.indexes : [];
    for (const ix of rawIdx) {
      if (typeof ix !== "object" || ix === null) continue;
      const io = ix as Record<string, unknown>;
      const mt = String(io.metricType || "COSINE");
      if (!distance) distance = mt;
      indexes.push({
        field: String(io.fieldName || vectorField || "vector"),
        indexType: String(io.indexName || io.indexType || "AUTOINDEX"),
        metricType: mt,
      });
    }
  } else if (engineKey === "elasticsearch") {
    const colObj =
      (raw[colName] as Record<string, unknown>) ||
      (Object.values(raw)[0] as Record<string, unknown>) ||
      {};
    const mappings = (colObj.mappings as Record<string, unknown>) || {};
    const props = (mappings.properties as Record<string, unknown>) || {};
    primaryField = "_id";
    fields.push({ name: "_id", type: "keyword", pk: true });
    for (const [pName, pVal] of Object.entries(props)) {
      if (typeof pVal !== "object" || pVal === null) continue;
      const po = pVal as Record<string, unknown>;
      const pType = String(po.type || "object");
      const dims = typeof po.dims === "number" ? po.dims : undefined;
      if (pType === "dense_vector" || dims) {
        vectorField = pName;
        if (dims) dimension = dims;
        const sim = String(po.similarity || "cosine");
        distance = sim;
        indexes.push({ field: pName, indexType: "HNSW", metricType: sim });
      }
      fields.push({ name: pName, type: pType, dimension: dims });
    }
  } else if (engineKey === "weaviate") {
    primaryField = "id";
    if (typeof raw.vectorIndexType === "string") {
      const vCfg = (raw.vectorIndexConfig as Record<string, unknown>) || {};
      const dist = String(vCfg.distance || "cosine");
      distance = dist;
      indexes.push({
        field: "vector",
        indexType: String(raw.vectorIndexType),
        metricType: dist,
      });
    }
    const props = Array.isArray(raw.properties) ? raw.properties : [];
    for (const p of props) {
      if (typeof p !== "object" || p === null) continue;
      const po = p as Record<string, unknown>;
      fields.push({
        name: String(po.name || ""),
        type: Array.isArray(po.dataType) ? po.dataType.join(" | ") : "text",
      });
    }
  } else if (engineKey === "chroma") {
    primaryField = "id";
    vectorField = "embedding";
    if (typeof raw.dimension === "number") dimension = raw.dimension;
    if (typeof raw.count === "number") count = raw.count;
    const meta = (raw.metadata as Record<string, unknown>) || {};
    distance = String(meta["hnsw:space"] || raw.distance || "cosine");
    fields.push(
      { name: "id", type: "string", pk: true },
      { name: "embedding", type: "FloatVector", dimension },
      { name: "document", type: "string" },
      { name: "metadata", type: "json" }
    );
    indexes.push({ field: "embedding", indexType: "HNSW", metricType: distance });
  } else if (engineKey === "pinecone") {
    primaryField = "id";
    vectorField = "values";
    if (typeof raw.dimension === "number") dimension = raw.dimension;
    if (typeof raw.totalVectorCount === "number") count = raw.totalVectorCount;
    else if (typeof raw.count === "number") count = raw.count;
    distance = String(raw.metric || raw.distance || "cosine");
    status = String(raw.status || "Ready");
    fields.push(
      { name: "id", type: "string", pk: true },
      { name: "values", type: "FloatVector", dimension },
      { name: "metadata", type: "json" }
    );
    indexes.push({
      field: "values",
      indexType: "Serverless/Pod",
      metricType: distance,
    });
  } else if (engineKey === "pgvector") {
    if (typeof raw.dimension === "number") dimension = raw.dimension;
    if (typeof raw.rowCount === "number") count = raw.rowCount;
    else if (typeof raw.count === "number") count = raw.count;
    if (typeof raw.vectorField === "string" && raw.vectorField) {
      vectorField = raw.vectorField;
    }
    const rawFields = Array.isArray(raw.fields) ? raw.fields : [];
    for (const f of rawFields) {
      if (typeof f !== "object" || f === null) continue;
      const fo = f as Record<string, unknown>;
      const fname = String(fo.name || "");
      const ftype = String(fo.type || fo.udt || "text");
      const udt = String(fo.udt || "").toLowerCase();
      const isPk = Boolean(fo.primaryKey);
      const isVecCol =
        udt === "vector" ||
        udt === "halfvec" ||
        udt === "sparsevec" ||
        /\b(vector|halfvec|sparsevec)\b/i.test(ftype);
      let colDim: number | undefined;
      if (isVecCol) {
        const m = /\((\d+)\)/.exec(ftype);
        if (m) colDim = Number(m[1]) || undefined;
        if (!vectorField && fname) vectorField = fname;
        if (!dimension && colDim) dimension = colDim;
      }
      if (isPk && !primaryField && fname) primaryField = fname;
      fields.push({
        name: fname,
        type: ftype,
        pk: isPk,
        dimension: colDim,
      });
    }
    const rawIndexes = Array.isArray(raw.indexes) ? raw.indexes : [];
    for (const ix of rawIndexes) {
      if (typeof ix === "string") {
        const methodMatch = /\bUSING\s+([A-Za-z0-9_]+)/i.exec(ix);
        const method = (methodMatch?.[1] || "BTREE").toUpperCase();
        const colMatch =
          /\bUSING\s+[A-Za-z0-9_]+\s*\(\s*(?:"([^"]+)"|([A-Za-z0-9_]+))/i.exec(
            ix
          );
        const idxCol =
          colMatch?.[1] ||
          colMatch?.[2] ||
          (method === "HNSW" || method === "IVFFLAT"
            ? vectorField || "embedding"
            : primaryField || "id");
        const lower = ix.toLowerCase();
        let metric = "—";
        if (lower.includes("_l2_ops")) metric = "L2";
        else if (lower.includes("_ip_ops")) metric = "IP";
        else if (lower.includes("_cosine_ops")) metric = "COSINE";
        else if (lower.includes("_hamming_ops")) metric = "HAMMING";
        else if (lower.includes("_jaccard_ops")) metric = "JACCARD";
        if ((method === "HNSW" || method === "IVFFLAT") && !status) {
          status = method.toLowerCase();
        }
        if (!distance && metric !== "—") {
          distance = metric;
        }
        indexes.push({
          field: idxCol,
          indexType: method,
          metricType: metric,
        });
      } else if (typeof ix === "object" && ix !== null) {
        const io = ix as Record<string, unknown>;
        indexes.push({
          field: String(io.field || vectorField || "embedding"),
          indexType: String(io.indexType || "HNSW"),
          metricType: String(io.metricType || "COSINE"),
        });
      }
    }
    if (!primaryField) primaryField = "id";
    if (!vectorField) vectorField = "embedding";
    if (!distance) distance = "COSINE";
    if (!status) status = "ready";
  }

  return {
    dimension,
    distance,
    count,
    status,
    primaryField,
    vectorField,
    namedVectors,
    namedVectorDims,
    fields,
    indexes,
    raw,
  };
}

export function buildExecutedRequestPreview(
  engineKey: string,
  colName: string,
  vec: number[],
  filterJson: string,
  limit: number,
  vectorField: string,
  vectorName?: string
): string {
  const trimmedFilter = filterJson.trim();
  let parsedFilter: unknown = undefined;
  if (trimmedFilter.startsWith("{")) {
    try {
      parsedFilter = JSON.parse(trimmedFilter);
    } catch {
      parsedFilter = trimmedFilter;
    }
  }
  if (engineKey === "qdrant") {
    const ep = vec.length === 0 ? "scroll" : "search";
    const cleanVn = (vectorName || "").trim();
    const vecPayload =
      vec.length > 0 && cleanVn ? { name: cleanVn, vector: vec } : vec;
    const body: Record<string, unknown> =
      vec.length === 0
        ? { limit, with_payload: true, with_vector: true }
        : { vector: vecPayload, limit, with_payload: true, with_vector: true };
    if (parsedFilter !== undefined) body.filter = parsedFilter;
    return JSON.stringify(
      { endpoint: `POST /collections/${colName}/points/${ep}`, body },
      null,
      2
    );
  }
  if (engineKey === "pgvector") {
    const vf = (vectorName || "").trim() || vectorField || "embedding";
    const wherePart = trimmedFilter ? ` WHERE (${trimmedFilter})` : "";
    const sql =
      vec.length === 0
        ? `BEGIN READ ONLY; SELECT * FROM ${colName}${wherePart} LIMIT ${limit}; ROLLBACK;`
        : `BEGIN READ ONLY; SELECT *, (${vf} <=> '[${vec.slice(0, 6).join(",")}${
            vec.length > 6 ? ",…" : ""
          }]'::vector) AS score FROM ${colName}${wherePart} ORDER BY score ASC LIMIT ${limit}; ROLLBACK;`;
    return JSON.stringify({ engine: "pgvector", sql }, null, 2);
  }
  if (engineKey === "milvus") {
    const ep = vec.length === 0 ? "query" : "search";
    const body: Record<string, unknown> =
      vec.length === 0
        ? { collectionName: colName, limit, outputFields: ["*"] }
        : { collectionName: colName, data: [vec], limit, outputFields: ["*"] };
    if (trimmedFilter) body.filter = trimmedFilter;
    return JSON.stringify(
      { endpoint: `POST /v2/vectordb/entities/${ep}`, body },
      null,
      2
    );
  }
  if (engineKey === "elasticsearch") {
    const body =
      vec.length > 0
        ? {
            size: limit,
            knn: {
              field: vectorField || "embedding",
              query_vector: vec,
              k: limit,
              num_candidates: Math.max(50, limit * 4),
              ...(parsedFilter ? { filter: parsedFilter } : {}),
            },
          }
        : { size: limit, query: parsedFilter ?? { match_all: {} } };
    return JSON.stringify(
      { endpoint: `POST /${colName}/_search`, body },
      null,
      2
    );
  }
  if (engineKey === "weaviate") {
    if (vec.length > 0) {
      return JSON.stringify(
        {
          endpoint: "POST /v1/graphql",
          query: `{ Get { ${colName}(nearVector: { vector: [${vec
            .slice(0, 6)
            .join(", ")}${vec.length > 6 ? ", …" : ""}] }, limit: ${limit}) { _additional { id distance certainty } } } }`,
        },
        null,
        2
      );
    }
    return JSON.stringify(
      { endpoint: `GET /v1/objects?class=${colName}&limit=${limit}` },
      null,
      2
    );
  }
  if (engineKey === "chroma") {
    return JSON.stringify(
      {
        endpoint:
          vec.length > 0
            ? `POST /api/v1/collections/${colName}/query`
            : `POST /api/v1/collections/${colName}/get`,
        body:
          vec.length > 0
            ? { query_embeddings: [vec], n_results: limit, where: parsedFilter }
            : { limit, where: parsedFilter },
      },
      null,
      2
    );
  }
  if (engineKey === "pinecone") {
    return JSON.stringify(
      {
        endpoint: "POST /query",
        body: {
          namespace: colName === "default" ? "" : colName,
          vector: vec,
          topK: limit,
          includeMetadata: true,
          ...(parsedFilter ? { filter: parsedFilter } : {}),
        },
      },
      null,
      2
    );
  }
  return JSON.stringify({ collection: colName, limit }, null, 2);
}

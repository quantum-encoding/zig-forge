#!/usr/bin/env python3
"""Vectors for a BEIR dataset, for tools/hybrid.py: python3 -I tools/embed.py DIR writes DIR/emb.npz

sentence-transformers/all-MiniLM-L6-v2 (Apache 2.0), mean over the words, not normalised, first 256
word pieces. Needs torch and transformers; THREADS (environment, 2).
"""
import json
import os
import sys

import numpy as np
import torch
from transformers import AutoTokenizer, AutoModel
torch.set_num_threads(int(os.environ.get("THREADS", "2")))
NAME = "sentence-transformers/all-MiniLM-L6-v2"
tokens = AutoTokenizer.from_pretrained(NAME)
model = AutoModel.from_pretrained(NAME).eval()


def embed(texts):
    order = np.argsort([-len(t) for t in texts])
    out = np.zeros((len(texts), 384), np.float32)
    with torch.inference_mode():
        for i in range(0, len(order), 32):
            part = order[i : i + 32]
            batch = tokens([texts[j] for j in part], padding=True, truncation=True, max_length=256, return_tensors="pt")
            states = model(**batch).last_hidden_state
            mask = batch["attention_mask"].unsqueeze(-1).float()
            out[part] = ((states * mask).sum(1) / mask.sum(1)).numpy()
    return out


top = sys.argv[1]
docs = [json.loads(x) for x in open(os.path.join(top, "corpus.jsonl"), encoding="utf-8")]
judged = {x.split("\t")[0] for x in list(open(os.path.join(top, "qrels", "test.tsv")))[1:]}
queries = [q for q in (json.loads(x) for x in open(os.path.join(top, "queries.jsonl"), encoding="utf-8")) if q["_id"] in judged]
np.savez(
    os.path.join(top, "emb.npz"),
    docs=embed([(d.get("title", "") + " " + d["text"]).strip() for d in docs]),
    doc_ids=[d["_id"] for d in docs],
    queries=embed([q["text"] for q in queries]),
    query_ids=[q["_id"] for q in queries],
)

# VOI-201: writes reference.json, the Python reference the gated GraniteReferenceCheck compares with.
# Run from a folder holding granite/onnx/model.onnx and granite/tokenizer.json (the pinned revision),
# in a venv with torch (CPU), sentence-transformers 5.x and onnxruntime. The model runs in float32.
# The script as run also added the Python tokenizer ids per sentence ("ids") to the file.
import json, os, numpy as np
from sentence_transformers import SentenceTransformer
import onnxruntime as ort
from tokenizers import Tokenizer
R="835ad14087e140460703cf0fae09f97d469d65c2"
sentences = [
 "The ring buffer holds four seconds of audio.",
 "How does the voice agent answer a question without dispatching a job?",
 "Board retrieval never blocks the turn.",
 "The journal is an append-only SQLite ledger.",
 "Der Ringpuffer speichert vier Sekunden Audio.",
 "Wie findet die App die laufenden Sitzungen?",
 "La mémoire de travail est enregistrée pour chaque tableau.",
 "Pourquoi le modèle vocal attend-il la recherche ?",
 "El agente de voz responde sin enviar un trabajo.",
 "¿Dónde se guardan los ajustes de la aplicación?",
 "音声エージェントはバックグラウンドの作業を待ちません。",
 "このボードのメモリには何が入っていますか？",
 "यह ऐप क्या करता है?",
 "आवाज़ एजेंट पृष्ठभूमि में काम भेजता है।",
 "语音助手不会等待检索完成。",
 "Il buffer circolare contiene quattro secondi di audio.",
 "Perché il modello aspetta la ricerca?",
 "O agente de voz responde sem enviar uma tarefa.",
 "Het werkgeheugen wordt per bord opgeslagen.",
 "ok thanks",
]
model = SentenceTransformer("ibm-granite/granite-embedding-97m-multilingual-r2", revision=R, device="cpu", model_kwargs={"torch_dtype": __import__("torch").float32})
vecs = model.encode(sentences, normalize_embeddings=True)
print("dim", vecs.shape)
sess = ort.InferenceSession("granite/onnx/model.onnx", providers=["CPUExecutionProvider"])
print("inputs", [(i.name, i.shape, i.type) for i in sess.get_inputs()])
print("outputs", [(o.name, o.shape) for o in sess.get_outputs()])
tok = Tokenizer.from_file("granite/tokenizer.json")
enc = tok.encode(sentences[0])
print("tokens", enc.ids[:5], enc.ids[-3:], len(enc.ids))
feeds = {"input_ids": np.array([enc.ids], dtype=np.int64), "attention_mask": np.ones((1,len(enc.ids)), dtype=np.int64)}
feeds = {k:v for k,v in feeds.items() if k in [i.name for i in sess.get_inputs()]}
out = sess.run(None, feeds)
cls = out[0][0,0]; cls = cls/np.linalg.norm(cls)
print("onnx vs st cos", float(cls @ vecs[0]))
json.dump({"revision": R, "sentences": sentences, "vectors": vecs.tolist(), "ids0": enc.ids}, open("granite-reference.json","w"), ensure_ascii=False)
print("st dtype", next(model.parameters()).dtype, "norm0", float(np.linalg.norm(vecs[0])))
cos=[]
for i,s in enumerate(sentences):
    e=tok.encode(s); o=sess.run(None,{"input_ids":np.array([e.ids],dtype=np.int64),"attention_mask":np.ones((1,len(e.ids)),dtype=np.int64)})[0][0,0]
    o=o/np.linalg.norm(o); cos.append(float(o@vecs[i]))
print("python onnx vs st min cos", min(cos))

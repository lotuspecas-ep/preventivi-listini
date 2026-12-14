# Librerie esterne (copie locali, versione fissa)

Caricate da `index.html` dalla v4.11 al posto delle CDN (audit sicurezza, punto 4.3).
Copie identiche ai pacchetti npm ufficiali; aggiornare una libreria è una scelta esplicita, con prova.

| File | Pacchetto npm | SHA-256 |
| --- | --- | --- |
| `supabase-js-2.120.0.js` | `@supabase/supabase-js@2.120.0` | `41d8bb734a812c41b876a55beb410fe817b5f3910effa2c0cae5199efdd1e474` |
| `jspdf-2.5.1.umd.min.js` | `jspdf@2.5.1` | `98ccf17aa10c20bb1301762618fcc9b6ab3a4e7f26b6071d64d0b41154df3875` |
| `html2canvas-1.4.1.min.js` | `html2canvas@1.4.1` | `e87e550794322e574a1fda0c1549a3c70dae5a93d9113417a429016838eab8cb` |

| `LPReportSans-Regular.ttf` | font (v4.27, report PDF) · Liberation Sans 2.1.5 ridotto e rinominato, licenza OFL 1.1 (`LPReportSans-OFL.txt`) | `1078c5bf05a51ece65e1fe3331b00264c91fa59aefd33f598d50320c7d5f0a7a` |
| `LPReportSans-Bold.ttf` | font (v4.27, report PDF) · Liberation Sans Bold 2.1.5 ridotto e rinominato, licenza OFL 1.1 | `cae82458ba0097a9ffed90b0316fb517ec5a0680d0a41aafd759091fce3ad2b4` |

Verifica: `npm pack <pacchetto>` e confronto dell'hash del file in `package/dist/`.

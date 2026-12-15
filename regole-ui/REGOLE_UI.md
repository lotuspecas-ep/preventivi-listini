# Regole UI · Copia Commissioni e portale cliente

**Versione 1, 15/12/2026.** Le regole valgono per ogni schermata nuova o modificata.

Prima di consegnare, il controllo automatico (`audit_regole.js`) deve dare:
- **0 violazioni bloccanti** a 360, 390, 768, 1024, 1280 e 1440 px;
- debito tipografico **non in aumento**.

Al 15/12/2026 il portale e le notifiche hanno debito zero. Il resto dell'app ha ancora corpi del vecchio sistema (12,5 · 13,5 px…) da portare in scala a poco a poco.

## 1. Caratteri
- **Un solo sistema.** `--font` per il testo, `--font-d` per i titoli: è la stessa famiglia, Segoe UI Variable su Windows e SF su Apple. Il monospazio serve solo per i codici (IBAN, numeri tecnici), con la classe `.mono`.
- **Scala dei corpi (px):** 11 (solo etichette maiuscole), 12, 13, 14 (base), 15, 16, 18, 20, 22, 24, 28, 32. Niente mezzi punti.
- **Pesi:**
  - 400 per il testo;
  - 600 per etichette, pulsanti e titoletti;
  - 700 per titoli e importi;
  - 800 solo da 24 px in su.
  - Niente 650 o 750.
- **Interlinea:** 1,2 per i titoli; da 1,35 a 1,5 per il testo.
- **Importi:** cifre tabellari (`tabular-nums`), mai a capo.
- **Maiuscolo:** solo per etichette brevi (11–12 px, spaziatura .06em).

## 2. Colori e contrasto
- Il testo usa `--ink`; il testo secondario usa `--muted`. **Mai attenuare il testo con `opacity`.**
- **Contrasto minimo:**
  - 4,5:1 sotto i 18 px;
  - 3:1 per titoli grandi.
  - Il primario `--teal` (#127C7A) con testo bianco arriva a 5:1.
- **Stati:** rosso `--danger`, verde #1E6B3A, ambra #7A4E00. Sempre con una parola, mai solo con il colore.

## 3. Pulsanti
- **Quattro varianti:**
  - piena: l'azione principale, una sola per gruppo;
  - tenue;
  - bordo;
  - link testuale.
- **Una sola altezza per riga:**
  - 40 px su computer e 44 px su telefono (`--ctl`);
  - nel portale sempre 44 px.
- **Misure:** raggio 10 px, testo 14 px peso 600, icona 18 px, spazio fra icona e testo 8 px.
- **Mai a capo dentro il pulsante.** Se lo spazio non basta, va a capo la riga intera.
- **Nelle liste,** stessa larghezza minima per i pulsanti (128 px nel portale). Su telefono le azioni affiancate si dividono la larghezza in parti uguali.

## 4. Allineamenti e spazi
- **Spazi** sempre multipli di 4: 4, 8, 12, 16, 20, 24, 28, 32.
- **Righe:** contenuto a sinistra; importo e azioni a destra, centrati sulla stessa linea (`grid-template-columns:minmax(0,1fr) auto`). Su telefono le azioni scendono sotto.
- **Schede:** raggio 16 px, bordo #DCE6E4, margine interno da 16 a 20 px.
- **Etichette (chip):** raggio 999.
- **Vietato:**
  - testo sovrapposto;
  - testo tagliato senza puntini;
  - scorrimento orizzontale della pagina.

## 5. Logo
- Sempre il file ufficiale SVG, **mai dentro riquadri o su fondi colorati aggiunti**.
- Sui fondi scuri si usa la versione bianca monocromatica.
- Altezza minima 28 px. Lo spazio libero attorno deve essere almeno metà dell'altezza del simbolo.

## 6. Codice
- **Nomi delle classi:** con il prefisso del componente (`pt…` per il portale, `nt…` per le notifiche, `ce…` per la scheda cliente, `tm…` per Report e Gestionale del team). Mai riusare classi generiche già esistenti: `.sec` del documento spostava i pulsanti del portale.
- **Nuove regole CSS:** in fondo al foglio di stile, nel blocco della versione.
- **Documento A4** (`#doc`, `.modpage`): ha una tipografia di stampa a parte. Non si tocca senza verificare l'impaginazione.
- **Testi nuovi:** nel dizionario, nelle lingue IT, EN, TR e DE. Il portale del cliente resta solo in italiano.

## 7. Verifica prima della consegna
1. Eseguire `audit_regole.js` su ogni vista toccata, alle sei larghezze: 0 bloccanti.
   - Si inietta nella pagina e si chiama `window.__auditUI({root})`.
2. Il debito (corpo, peso, contrasto, bersaglio) non deve aumentare.
3. Guardare a occhio le foto a 390 e 1280 px delle schermate toccate.

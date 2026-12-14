# Modelli email di Supabase Auth (v4.26.2)

Copia dei modelli impostati in Supabase → Authentication → Emails → Templates.
Si aggiornano a mano nel pannello: questi file servono da riferimento e da storico.

- `reset-password.subject.txt` / `reset-password.html`: email «Password dimenticata».
  Lingua da `user_metadata.lingua` (`{{ .Data.lingua }}`), allineata dall'app e da lp-accessi; senza lingua → italiano.
  Il link porta alla pagina dell'app `?accesso=<token_hash>&lingua=xx`: il codice si consuma solo con «Continua»
  (verifyOtp recovery), quindi gli antivirus della posta che aprono i link non lo bruciano. Vale «Email OTP expiration» (24 ore).

Le email partono davvero agli utenti solo con l'SMTP personalizzato (info@lotuspecas.it): con il servizio
predefinito Supabase consegna solo agli indirizzi del team dell'organizzazione.

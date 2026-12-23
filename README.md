# Radar Mercati

Dashboard finanziaria personale con treemap S&P 500 e Nasdaq 100, livelli chiave NQ/ES (sessioni, ADR 14g, Brinks, vettoriali PVSRA 200%), grafici PVSRA intraday/giornalieri, gap di apertura, news tradotte in italiano e calendario economico.

## Aggiornamento automatico su GitHub Pages
Il workflow [update.yml](.github/workflows/update.yml) aggiorna automaticamente tutti i dati **ogni 10 minuti durante la sessione NY** (`09:30–16:00 ET`, DST-safe), **ogni ora nelle altre sessioni feriali** (Asia, Londra, Pre-Market, After-Hours) e **salta automaticamente weekend e festivi NYSE**. Supporta anche l'avvio manuale dalla tab **Actions** di GitHub.

### Abilitare analisi AI complete (opzionale)
1. Ottieni una chiave API gratuita su [Google AI Studio](https://aistudio.google.com/).
2. Nel repository GitHub vai su **Settings → Secrets and variables → Actions → New repository secret**.
3. Crea il secret `GEMINI_API_KEY` con la tua chiave.

## Uso locale (Windows)
- `Apri Radar Mercati.bat` — avvia il server locale e apre il browser.
- `Aggiorna Mercati.bat` — aggiorna subito prezzi, candele PVSRA, news in italiano e calendario.
- `Installa Aggiornamento Automatico.bat` — pianifica l'aggiornamento automatico su Windows.

@echo off
cd /d "%~dp0"
echo Installazione aggiornamento automatico nei giorni feriali (09:00, 14:45, 16:00, 22:15)...
set "CMD=powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%~dp0aggiorna.ps1\""

schtasks /Create /F /TN "RadarMercati_0900" /TR "%CMD%" /SC WEEKLY /D MON,TUE,WED,THU,FRI /ST 09:00
schtasks /Create /F /TN "RadarMercati_1445" /TR "%CMD%" /SC WEEKLY /D MON,TUE,WED,THU,FRI /ST 14:45
schtasks /Create /F /TN "RadarMercati_1600" /TR "%CMD%" /SC WEEKLY /D MON,TUE,WED,THU,FRI /ST 16:00
schtasks /Create /F /TN "RadarMercati_2215" /TR "%CMD%" /SC WEEKLY /D MON,TUE,WED,THU,FRI /ST 22:15

echo.
echo Attivita pianificate create con successo!
echo Puoi verificarle o disattivarle da "Utilita di pianificazione" di Windows.
pause

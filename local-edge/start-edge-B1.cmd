@echo off
chcp 65001 >nul
cd /d "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge"
if exist "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\edge-B1.log" (
  for %%A in ("C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\edge-B1.log") do if %%~zA GTR 10485760 move /y "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\edge-B1.log" "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\edge-B1.log.old" >nul
)
"C:\Program Files\nodejs\node.exe" "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\src\server.mjs" >> "C:\Users\النظاري لقطع الغيار\.gemini\antigravity\scratch\ALNDARI\local-edge\edge-B1.log" 2>&1
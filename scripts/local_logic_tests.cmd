@echo off
rem Local logic assertions (Windows): 143 query-understanding checks + 30 tile-geometry/rule checks
rem + 12 SigLIP word-gate checks (batch 172) + 26 app-self text checks (batch 173/176/178)
rem + Python mirror + 2.0 image-slot migration state machine (scripts\sim_image_slot_test.py)
rem + screenshot-tile storage simulation (scripts\sim_photo_tiles_test.py, batch 170)
rem + app-self screenshot storage simulation (scripts\sim_app_self_test.py, batch 173)
rem + search feature table row format (scripts\search_feature_row_test.swift, batch 175)
rem + bare multi-word merge display scale (scripts\bare_merge_scale_test.swift, batch 178)
rem + gender-word person gate / second opinion (scripts\gender_person_gate_test.swift, batch 181)
rem + people-grouping diagnostics tables (scripts\people_diagnostics_test.swift, batch 182)
rem + face gate policy / one-off backfill switch (scripts\face_gate_policy_test.swift, batch 183)
rem + face backfill bookkeeping SQL simulation (scripts\sim_face_backfill_test.py, batch 183)
rem + people naming keep-largest rule (scripts\people_naming_test.swift, batch 184)
rem + people routing decision (scripts\people_routing_test.swift, batch 186)
rem + same-name merge verification (scripts\same_name_merge_test.swift with scripts\win_stubs, batch 184/186).
rem Runs in seconds before pushing - no macOS CI queue (created 2026-10-23 after
rem repeated capacity rejections on macOS runners during US peak hours).
rem One-time deps:
rem   winget install Swift.Toolchain          (installs to %%LocalAppData%%\Programs\Swift)
rem   VS Build Tools 2022 + C++ workload      (swiftc linking needs MSVC env)
rem Usage: cmd /c scripts\local_logic_tests.cmd
setlocal
set "SWROOT=%LocalAppData%\Programs\Swift"
set "TC="
for /d %%D in ("%SWROOT%\Toolchains\*") do if not defined TC set "TC=%%D"
set "PLAT="
for /d %%D in ("%SWROOT%\Platforms\*") do if not defined PLAT set "PLAT=%%D"
set "RT="
for /d %%D in ("%SWROOT%\Runtimes\*") do if not defined RT set "RT=%%D"
if not defined TC echo [SKIP] Swift toolchain not found. Run: winget install Swift.Toolchain & exit /b 1
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul 2>&1
set "PATH=%TC%\usr\bin;%RT%\usr\bin;%PATH%"
set "SDKROOT=%PLAT%\Windows.platform\Developer\SDKs\Windows.sdk"
cd /d "%~dp0.."

echo == Query understanding 143 assertions (local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_qtest.exe" scripts\query_understanding_test.swift MediaSeek\Core\QueryUnderstanding.swift MediaSeek\Core\LabelZh.swift MediaSeek\Core\LabelZhExtra.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_qtest.exe"
if errorlevel 1 exit /b 1

echo == Tile geometry + screenshot-tile rule 30 assertions (batch 167-170, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_tilegeom_test.exe" scripts\tile_geometry_test.swift MediaSeek\Core\TileGeometry.swift MediaSeek\Core\TileRule.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_tilegeom_test.exe"
if errorlevel 1 exit /b 1

echo == SigLIP word gate 12 assertions (batch 172, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_wordgate_test.exe" scripts\siglip_word_gate_test.swift MediaSeek\Core\SiglipWordGate.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_wordgate_test.exe"
if errorlevel 1 exit /b 1

echo == App-self screenshot text 26 assertions (batch 173, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_appself_text_test.exe" scripts\app_self_text_test.swift MediaSeek\Core\AppSelfText.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_appself_text_test.exe"
if errorlevel 1 exit /b 1

echo == Search feature row 15 assertions (batch 175, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_feature_row_test.exe" scripts\search_feature_row_test.swift MediaSeek\Core\SearchFeatureLog.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_feature_row_test.exe"
if errorlevel 1 exit /b 1

echo == Bare merge scale 9 assertions (batch 178, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_bare_merge_test.exe" scripts\bare_merge_scale_test.swift MediaSeek\Core\BareMergeScale.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_bare_merge_test.exe"
if errorlevel 1 exit /b 1

echo == Gender-word person gate + second opinion 24 assertions (batch 181, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_gender_gate_test.exe" scripts\gender_person_gate_test.swift MediaSeek\Core\QueryUnderstanding.swift MediaSeek\Core\LabelZh.swift MediaSeek\Core\LabelZhExtra.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_gender_gate_test.exe"
if errorlevel 1 exit /b 1

echo == People grouping diagnostics 33 assertions (batch 182/183/185, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_people_diag_test.exe" scripts\people_diagnostics_test.swift MediaSeek\Core\PeopleDiagnostics.swift MediaSeek\Core\FaceGatePolicy.swift MediaSeek\Core\QueryUnderstanding.swift MediaSeek\Core\LabelZh.swift MediaSeek\Core\LabelZhExtra.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_people_diag_test.exe"
if errorlevel 1 exit /b 1

echo == Face gate policy 7 assertions (batch 183, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_face_gate_test.exe" scripts\face_gate_policy_test.swift MediaSeek\Core\FaceGatePolicy.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_face_gate_test.exe"
if errorlevel 1 exit /b 1

echo == People naming rules 31 assertions (batch 184/185/186, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_people_naming_test.exe" scripts\people_naming_test.swift MediaSeek\Core\PeopleNaming.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_people_naming_test.exe"
if errorlevel 1 exit /b 1

echo == People routing 15 assertions (batch 186, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_people_routing_test.exe" scripts\people_routing_test.swift MediaSeek\Core\PeopleRouting.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_people_routing_test.exe"
if errorlevel 1 exit /b 1

echo == People incremental regroup assertions (batch 188, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_incremental_test.exe" scripts\people_incremental_test.swift MediaSeek\Core\PeopleIncremental.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_incremental_test.exe"
if errorlevel 1 exit /b 1

echo == People locking assertions (batch 202, local swiftc) ==
swiftc -O -o "%TEMP%\mediaseek_people_locking_test.exe" scripts\people_locking_test.swift MediaSeek\Core\PeopleLocking.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_people_locking_test.exe"
if errorlevel 1 exit /b 1

echo == Same-name merge 21 assertions (batch 184/186, local swiftc + Accelerate stub) ==
if not exist "%TEMP%\mediaseek_win_stubs\Accelerate.swiftmodule" (
  if not exist "%TEMP%\mediaseek_win_stubs" mkdir "%TEMP%\mediaseek_win_stubs"
  swiftc -emit-module -emit-module-path "%TEMP%\mediaseek_win_stubs\Accelerate.swiftmodule" -module-name Accelerate scripts\win_stubs\accelerate_stub.swift
  if errorlevel 1 echo [FAIL] stub module & exit /b 1
)
swiftc -O -I "%TEMP%\mediaseek_win_stubs" -o "%TEMP%\mediaseek_snmerge_test.exe" scripts\same_name_merge_test.swift scripts\win_stubs\accelerate_stub.swift MediaSeek\Core\DuplicateScanner.swift scripts\win_stubs\facerecovery_stub.swift
if errorlevel 1 echo [FAIL] compile error & exit /b 1
"%TEMP%\mediaseek_snmerge_test.exe"
if errorlevel 1 exit /b 1

echo == Python mirror exhaustive (dictionary/labels/generic) ==
python scripts\label_tokens_mirror.py
if errorlevel 1 exit /b 1

echo == Image slot migration state machine (2.0, mirrors ModelManager) ==
python scripts\sim_image_slot_test.py
if errorlevel 1 exit /b 1

echo == Screenshot tile storage simulation (batch 170, Python sqlite3) ==
python scripts\sim_photo_tiles_test.py
if errorlevel 1 exit /b 1

echo == App-self screenshot storage simulation (batch 173, Python sqlite3) ==
python scripts\sim_app_self_test.py
if errorlevel 1 exit /b 1

echo == Face backfill bookkeeping SQL simulation (batch 183, Python sqlite3) ==
python scripts\sim_face_backfill_test.py
if errorlevel 1 exit /b 1

echo == Recovery cache rename SQL simulation (batch 189, Python sqlite3) ==
python scripts\sim_recover_cache_test.py
if errorlevel 1 exit /b 1

echo == Excluded photos SQL simulation (batch 190, Python sqlite3) ==
python scripts\sim_face_block_test.py
if errorlevel 1 exit /b 1

echo == User tag origin SQL simulation (batch 195, Python sqlite3) ==
python scripts\sim_tag_origin_test.py
if errorlevel 1 exit /b 1

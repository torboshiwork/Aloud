# Aloud

macOS menu-bar dictation app (Swift) — กด Fn ค้างแล้วพูด → Groq STT → LLM แก้คำ → paste ลงแอปที่ใช้อยู่

Fork ของ [Gamezxz/WhisperApp](https://github.com/Gamezxz/WhisperApp) · rebrand เป็น "Aloud" ที่ v2.0.0

## สถานะปัจจุบัน

- **ชื่อ:** Aloud · bundle `Aloud.app` · executable `Aloud` · SPM target `Aloud` · bundle ID `com.torboshi.aloud`
- **ข้อมูลผู้ใช้:** `~/.aloud/` — key, `dictionary.txt`, `debug.log` (ทุกไฟล์ chmod 0600 โดยแอปเอง)
- **Hotkey default:** Fn, hold-to-talk · toggle mode = เคาะ 2 ครั้งเริ่ม เคาะ 1 ครั้งหยุด (`HotkeyManager.swift`)
- **Provider:** Groq เจ้าเดียว — key เดียวใช้ทั้ง STT (`whisper-large-v3`) + correction (`qwen/qwen3.8-27b`)
  AI Correction **เปิดเป็นค่า default** (v2.3.0) — prompt แบบแก้เฉพาะคำผิด + guard ทิ้งผลถ้าแก้เกิน 15%
- **ก่อนส่ง STT** (`SpeechAudio.swift`): ไม่มีเสียงพูด ≥0.25s → ไม่ส่ง (Whisper แต่งประโยคใส่ความเงียบเสมอ),
  ย่อช่วงเงียบเหลือ ≤0.6s, ขยายเสียงเบาสูงสุด 10×
- **prompt ของ Whisper เป็นรายการคำเท่านั้น ห้ามเป็นประโยค** — ประโยคที่ตรงกับสิ่งที่พูดทำให้ Whisper ข้ามเสียงท่อนนั้น
  (วัดได้: หายครึ่งเทค) มี guard ถามซ้ำแบบไม่มี prompt ถ้าได้ < 4 ตัวอักษร/วินาที (เทคที่พูด ≥10 วิ ใช้ < 6)
- **Whisper พิมพ์ prompt ออกมาเป็นคำตอบได้** ตอนพูดเบาหรือสั้น ("ภาษาไทยปนคำอังกฤษ" นำหน้าข้อความ) `echoesPrompt` จับแล้วถอดใหม่แบบไม่ใส่ prompt
- **`compression_ratio` ใช้เกณฑ์ 2.4 กับภาษาไทยไม่ได้** — วัดเป็น byte UTF-8 และ Groq รายงานทั้งหน้าต่าง ~30 วิ
  เสียงพูดปกติได้ 2.18–2.46 เกณฑ์ 2.4 เคยทำท่อนกลางของเทคยาวหาย ตอนนี้ข้อความ non-ASCII เกินครึ่งใช้ 3.5 (v2.3.3)
- **พูดซ้อนได้** (v2.4.0): `TakeQueue` วางข้อความตามลำดับที่พูด ทุก ticket ต้อง finish เสมอ ไม่งั้น take ถัดไปค้าง
- **ถอดไม่สำเร็จ = เก็บเสียง** ที่ `~/.aloud/failed/` (ล่าสุด 5 ไฟล์, 24 ชม.) ส่วน "ไม่มีเสียงพูด" ลบทันที
- **ส่งเฉพาะเสียงที่อยู่ใกล้เสียงพูดชัด** (`SpeechAudio.swift`) เกณฑ์ต่ำ (`softRMS`) ใช้แค่บอกว่า "พูดเบาไป" ห้ามใช้เลือกเสียงที่ส่ง: v2.5.0–2.5.4 ส่งเสียงห้องช่วงกด Fn ค้างก่อนพูดไปด้วย แล้ว Whisper แต่งคำนำหน้า ("Private, Private") หรือพังทั้งเทค
- **เริ่มพร้อมเครื่อง:** `LoginItem` ใน `AppDelegate.swift` ใช้ `SMAppService` เปิดให้ครั้งเดียวตอนรันครั้งแรก แล้วเคารพที่ผู้ใช้เลือก
- **self-check ใช้ `precondition` เท่านั้น** `assert` ถูกตัดทิ้งใน release build
- **ไมค์:** เปิดค้าง 5 นาทีหลังพูดจบแล้วปล่อย (`warmIdleSeconds` ใน `AudioRecorder.swift`)
  cold start ของ AVAudioEngine วัดได้ 372ms ถ้าปล่อยทันทีคำแรกจะหาย
- **เส้นเสียง** (`WaveformView.swift`): ไหลขวาไปซ้ายให้เห็นช่วงเงียบ ความสูงมาจากเสียงจริงเท่านั้น ห้ามใส่ค่าสุ่ม ไม่งั้นช่วงเงียบจะดูเหมือนมีเสียง
- **เทียบการตั้งค่าด้วยเสียงจริง:** `defaults write com.torboshi.aloud keepTakesForTesting -bool true` แล้วไฟล์เสียงดิบทุกเทคจะไปอยู่ที่ `~/.aloud/samples/` ปิดด้วย `defaults delete` และลบโฟลเดอร์ทิ้งเมื่อเสร็จ
  ผลเทียบ 2026-11-30 (8 ประโยค เสียงผู้ใช้): ตัดเสียงแบบ v2.3.2 กับแบบใหม่ได้ข้อความตรงกันทุกประโยค · large-v3 ผิด 7.9% ส่วน turbo ผิด 20%
- **Logo:** `assets/Aloud.icns` สร้างจาก `assets/Codex Image Sep 10, 2026, 02_27_31 AM.png` ด้วย sips + iconutil

## อย่าเปลี่ยนถ้าไม่จำเป็น

- **bundle ID** — TCC ผูกสิทธิ์ไมค์ + Accessibility กับ bundle ID + code signature เปลี่ยนเมื่อไหร่ผู้ใช้ต้องกดอนุญาตใหม่หมด
- **ชื่อโมเดล** `whisper-large-v3` และคำว่า Whisper ที่หมายถึงตัวโมเดล — ไม่ใช่ชื่อแอป อย่า rebrand ทับ

## Build & Release

- `./run.sh` — build + เปิดแอป (dev loop)
- `./make_app.sh` — build → sign → **ติดตั้งทับ `/Applications/Aloud.app` ให้เลย** (กัน 2 ก๊อปปี้คนละเวอร์ชัน)
- `./make_dmg.sh` — ต้องมี Developer ID + keychain profile `aloud-notary` ⇒ **ต้องสมัคร Apple Developer Program $99/ปี ซึ่งตอนนี้ยังไม่ได้สมัคร** ใช้ไม่ได้
- เซ็นด้วย "Apple Development" อยู่ — แจกให้เครื่องอื่นต้องกด Open Anyway เอง
  เครื่องใหม่ต้องมีใบรับรองนี้ + Apple WWDR G3 intermediate ไม่งั้น `make_app.sh` ตกไป ad-hoc แล้วสิทธิ์หลุดทุก build
- อัปเวอร์ชันทุกครั้งที่แก้เสร็จ: `CFBundleShortVersionString` **และ** `CFBundleVersion` ให้ตรงกัน 

## เว็บ (GitHub Pages)

- source ที่ `docs/` — ยังไม่ได้เปิด Pages
- `SUFeedURL` ชี้ `https://torboshiwork.github.io/Aloud/appcast.xml` · `docs/appcast.xml` **ตั้งใจให้ว่าง**
  (ของเดิมชี้ appcast ของ Gamezxz — กด Check for Updates แล้วบิลด์คนอื่นจะมาทับ)
- ลบ `SUPublicEDKey` ของเจ้าของเดิมออกแล้ว ถ้าจะแจก update เองต้อง gen คู่กุญแจใหม่

## ค้าง / ทำต่อได้

- **ยังไม่มี LICENSE** ทั้งใน repo นี้และต้นทาง ⇒ ตามกฎหมายคือสงวนสิทธิ์ทั้งหมด
  ใช้เองได้ แต่**แจกจ่ายสาธารณะยังไม่มีสิทธิ์** จนกว่าจะขอ LICENSE จาก Gamezxz
- `windows/` ยังเป็นแบรนด์เดิมทั้งโฟลเดอร์ (พอร์ต Windows แยก build/test ไม่ได้บนเครื่องนี้)
- ความแม่นภาษาไทย: Groq มีแค่ `whisper-large-v3` / `-turbo` ทางต่อคือ ElevenLabs Scribe (~$0.22/ชม.) ซึ่ง `STTProvider.swift` รองรับอยู่แล้ว แต่ dictionary จะเงียบเพราะยังไม่ได้ส่ง `keyterms`

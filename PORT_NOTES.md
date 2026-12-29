# iPhone 15 family port notes (24A446)

Status: **source patch only** — applied in this checkout, never compiled or
run on a device (no macOS/Xcode on the authoring machine). Everything below
is derived from the sources listed under "Where the numbers come from" and
cross-checked by a static script; treat on-device results as unproven until
someone builds and runs it.

## Scope

Whole iPhone 15 family on iOS 27.0.1 (24A446):

| Machine | Model | Target kind | Basis |
|---|---|---|---|
| iPhone15,4 | iPhone 15 | 24A446A16 (new) | demo152 hardware-validated KRW plan + lara signed profile |
| iPhone15,5 | iPhone 15 Plus | 24A446A16 (new) | same values as 15,4; lara signed profile differs only in machine |
| iPhone16,1 | iPhone 15 Pro | 24A446H18Phone16 (existing builder, extended dispatch) | lara signed profile; H16 kernel shared with 16,2 |
| iPhone16,2 | iPhone 15 Pro Max | 24A446H18Phone16 (existing) | lara signed profile; builder corrected (see below) |

Other 24A446 builds of these machines (24B119 / 24B156 etc.) are out of
scope; 24A446 is the target.

## Where the numbers come from

- **lara fork** (Ping-2o/lara-f2): exact signed profiles for
  iPhone15,4 / 15,5 / 16,1 / 16,2 on 24A446 (64-bit JSON, loaded with a
  BigInt-aware parser).
- **demo152** (EliasGabr/demo152): iPhone15,4 entry in
  sources/krw/target_profile.m, its krw.m, and the runtime validation record
  for 15,4 on 27.0.1/24A446 (KASLR, kreadbuf, kwritebuf, KRW PROOF PASS,
  exact restore).
- **raw offsets DB** (builds/*.json): rounded addresses, exact thread
  offsets with evidence sites.

## What changed (all uncommitted)

1. **Hvrizxn/Terminus/krw/target_profile.m** — four new entries appended:
   iphone15,4-24A446, iphone15,5-24A446, iphone16,1-24A446,
   iphone16,2-24A446 (there was no 16,2 profile before this patch).
2. **Hvrizxn/TweakCore/offsets_24a94425.h**
   - New enum value KRWDuoRemoteCallTarget24A446A16.
   - Dispatch: iPhone16,2 now also matches iPhone16,1 on 24A446; new
     branch for iPhone15,4 / iPhone15,5 on 24A446.
   - New A16 builder (copy of the A15 builder with the 15,4/15,5 data).
   - H18Phone16 builder corrected: allproc -> 0xfffffff00b364580, thread
     ROP/JOP keys -> 0x1c8/0x1d0, thread_machine_user_state -> 0x108.
     (The builder existed before but was unreachable, so nobody had hit the
     wrong values yet.)
3. **Hvrizxn/TweakCore/duo_milestone.m** — RCIsOldKernelVALayout includes
   A16; new helper RCIsA15OrA16Target() (A15 || A16) replaces the A15-only
   checks for the shared-slide discovery gate, fastGeneral, quietGeneral
   and the runnable non-main-thread scan.
4. **Hvrizxn/TweakCore/TCProcess.m** — process layout now comes from
   offsets->allproc / proc_pid / proc_name / proc_task / proc_list_next
   instead of a hardcoded A15-only allproc + offsets and an
   iphone14,2-24A446 profile check.
5. **Hvrizxn/Terminus/krw/krw.m** — ProfileAcceptsCompletedModelLoad also
   accepts iPhone16,1 (same H16 kernel/plan as 16,2, whose signed plan sets
   accepts_completed_load).
6. **Hvrizxn/UI/ExploitView.swift** — the static "iPhone 13 Pro" caption is
   now the live device machine + OS version.
7. **Hvrizxn/TweakCore/duo_worker_io.h** — stale "exact iPhone19,4 /
   24A94425 build" comment reworded.

## Decisions worth knowing

- **iPhone15,4 / 15,5 template plan = demo152's validated plan**, not
  lara's signed zero_s6 plan: read_template, write_max_template,
  write_exact6_template, zero_h18_template, zeroMapCount 2,
  capabilities 0xbff (11 flags, no NoTargetZero), hwxCPUSubtype 6
  (ANE arch h15). The subtype-7 carriers and the subtype-11 zero_h18
  carrier are retargeted by templateNamed: (byte at offset 8 -> 6).
  lara's read_s6_template / zero_s6_template are intentionally not
  bundled or referenced.
- **iPhone16,1 / 16,2** use capabilities 0xfff (including NoTargetZero),
  hwxCPUSubtype 7, same templates as above, zeroMapCount 2.
- **A16 pid_hash_descriptor = 0** so PID lookup uses the allproc walk,
  exactly like the hardware-validated A15 builder. The lara profile lists a
  hash candidate (0xfffffff00af97108) but that path is unvalidated on 15,4;
  the hash failure path does not fall back to the walk.
- **Known discrepancy, left alone on purpose:** the existing A15
  (iPhone14,2) builder still has thread_rop_pid/jop_pid = 0x1d0/0x1d8 from
  the 24A94425 base, while both the signed 14,2 profile and the raw DB
  put them at 0x1c8/0x1d0. The A16 builder and the corrected H18Phone16
  builder use 0x1c8/0x1d0. The A15 builder was not touched because it was
  previously reported working on 14,2 hardware and changing it without a
  test device is riskier than documenting it; fix it to 0x1c8/0x1d0 if
  14,2 RemoteCall misbehaves.
- **H18Phone16 excluded from RCIsA15OrA16Target()**: the A15/A16 tuning
  helper paths have not been exercised on 16,1/16,2.
- **proc_task on 16,1/16,2** is 0 in the builder and derived at runtime
  (RCDeriveProcTaskOffset / TerminusResolvedProcTaskOffset), as before.

## Untested / caveats

- Nothing here has been compiled. No .ipa was produced.
- 15,4: KRW layer is hardware-validated per demo152; the TweakCore
  RemoteCall overlay on top of it is still listed as pending by demo152.
  15,5 is data-identical to 15,4.
- 16,1: profile-derived only (shares the H16 kernel with 16,2).
- 16,2: profile/DB-derived; H18Phone16 builder values were fixed, not
  run.
- 24B119 / 24B156 builds of these machines are not matched.

## Build (on macOS with Xcode)

```
cd hvrizxn
xcodegen generate
xcodebuild -project Hvrizxn.xcodeproj -scheme Hvrizxn -sdk iphoneos \
  -arch arm64e -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

## Static verification (scratch helper, not shipped)

`node tools/verify_iphone15.js` from the scratch root compares the patched
sources against the signed lara profiles, demo152's validated 15,4 entry
and the raw DB: profile fields/addresses/template names + bundled template
SHA-256, A16 and H18Phone16 builder fields, dispatch branches, gate helper
usage, TCProcess/UI/krw.m edits. 454 checks, all passing at time of
writing.

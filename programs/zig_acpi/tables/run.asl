/* Methods for src/test_run.zig, which says what each gives. iasl -oa -p run run.asl */
DefinitionBlock ("", "DSDT", 2, "ZFORGE", "RUN", 1)
{
    Name (NUM, 5)
    Name (STR, "abc")
    Name (BUF, Buffer (4) { 1, 2, 3, 4 })
    Name (PKG, Package (3) { 1, NUM, Package () { 7 } })
    Mutex (MTX, 2)
    Mutex (LOW, 1)
    Event (EVT)
    Device (\_SB.DEV0) { Name (_ADR, 0x001F0002) }

    OperationRegion (MEM, SystemMemory, 0x1000, 0x20)
    Field (MEM, ByteAcc, NoLock, Preserve) { FA, 4, FB, 4, FC, 12, , 4, IDX, 8, DAT, 8 }
    Field (MEM, DWordAcc, NoLock, WriteAsOnes) { Offset (8), W1, 4 }
    Field (MEM, DWordAcc, NoLock, WriteAsZeros) { Offset (12), W0, 4 }
    Field (MEM, ByteAcc, NoLock, Preserve) { Offset (16), LNG, 96 }
    Field (MEM, AnyAcc, NoLock, Preserve) { Offset (28), ANY, 16, , 8, AN1, 8 }
    IndexField (IDX, DAT, ByteAcc, NoLock, Preserve) { Offset (2), IX2, 8, IX3, 16 }
    Field (MEM, ByteAcc, NoLock, Preserve) { Offset (6), BNK, 8 }
    BankField (MEM, BNK, 3, ByteAcc, NoLock, Preserve) { Offset (7), BKF, 8 }

    /* Calls, locals, control */
    Method (SUM, 2) { Return (Add (Arg0, Arg1)) }
    Method (T001) { Local0 = SUM (2, SUM (3, 4))  Return (Local0) }
    Method (T002) { Local0 = 0  Local1 = 0
        While (Local0 < 10) { Local0++  If (Local0 == 3) { Continue }  If (Local0 == 6) { Break }  Local1 += Local0 }
        Return (Local1) }
    Method (T003) { If (NUM == 4) { Return (1) } ElseIf (NUM == 5) { Return (2) } Else { Return (3) } }
    Method (T004) { Name (TMP, 9) Return (TMP) }
    Method (FAC, 1) { If (Arg0 <= 1) { Return (1) } Return (Arg0 * FAC (Arg0 - 1)) }
    Method (T005) { Return (FAC (10)) }
    Method (NONE) { If (NUM == 0) { Return (1) } }
    Method (T006) { Local0 = NONE () Return (Local0) }
    Method (T007) { While (1) { } }
    Method (T008) { Return (T008 ()) }

    /* References */
    Method (INC, 1) { Arg0 = 77 }
    Method (T010) { Local0 = 5 INC (RefOf (Local0)) Return (Local0) }
    Method (T011) { Local0 = 5 INC (Local0) Return (Local0) }
    Method (T012) { Local0 = Buffer (3) { 1, 2, 3 } Local0 [1] = 9 Return (Local0) }
    Method (T013) { Local0 = PKG Local0 [0] = 8 Return (DerefOf (PKG [0])) }
    Method (T014) { Return (DerefOf (PKG [1])) }
    Method (T015) { Return (DerefOf (DerefOf (PKG [2]) [0])) }
    Method (T016) { Local0 = "\\_SB.DEV0._ADR" Return (DerefOf (Local0)) }
    Method (T017) { If (CondRefOf (\NOPE)) { Return (1) } If (CondRefOf (NUM, Local0)) { Return (DerefOf (Local0)) } Return (3) }
    Method (T018) { Local0 = Package (10) { }
        Local0 [0] = ObjectType (NUM)
        Local0 [1] = ObjectType (STR)
        Local0 [2] = ObjectType (BUF)
        Local0 [3] = ObjectType (PKG)
        Local0 [4] = ObjectType (FA)
        Local0 [5] = ObjectType (\_SB.DEV0)
        Local0 [6] = ObjectType (EVT)
        Local0 [7] = ObjectType (SUM)
        Local0 [8] = ObjectType (MTX)
        Local0 [9] = ObjectType (MEM)
        Return (Local0) }
    Method (T01F) { Local0 = Package (2) { 0, 0 } Local0 [0] = RefOf (Local0) Local0 [1] = Local0 [0] Return (1) }
    Method (BAD) { Name (TMP, 3) Return (RefOf (TMP)) }
    Method (T019) { Local0 = BAD () Return (DerefOf (Local0)) }

    /* Conversions */
    Method (T020) { Return (Add ("1F", 1)) }
    Method (T021) { Return (Concatenate ("n=", 0x2A)) }
    Method (T022) { Return (Concatenate (1, 2)) }
    Method (T023) { Return (Concatenate (BUF, "xy")) }
    Method (T024) { Return (ToHexString (0x2A)) }
    Method (T025) { Return (ToDecimalString (BUF)) }
    Method (T026) { Return (ToInteger ("42")) }
    Method (T027) { Return (ToInteger ("0x42")) }
    Method (T028) { Return (ToBCD (1234)) }
    Method (T029) { Return (FromBCD (0x1234)) }
    Method (T02A) { Return (Mid ("abcdef", 2, 3)) }
    Method (T02B) { Return (ToString (Buffer () { 0x41, 0x42, 0, 0x43 })) }
    Method (T02C) { Return (SizeOf (STR) + SizeOf (BUF) + SizeOf (PKG)) }
    Method (T02D) { Name (KEEP, Buffer (4) { 1, 2, 3, 4 }) KEEP = 0x0807060504030201 Return (KEEP) }
    Method (T02E) { Name (KIND, "x") CopyObject (3, KIND) KIND = "10" Return (KIND) }
    Method (T02F) { Return (Match (Package () { 1, 5, 9, 13 }, MGT, 4, MLT, 13, 2)) }
    Method (T030) { Return (FindSetLeftBit (0x50) * 256 + FindSetRightBit (0x50)) }
    Method (T031) { Divide (17, 5, Local0, Local1) Return (Local0 * 16 + Local1) }
    Method (T032) { Return (17 / (NUM - 5)) }
    Method (T033) { Return (Concatenate (STR, \_SB.DEV0)) }
    Method (T034) { Return (1 << 64) }
    Method (T035) { Return (LLess ("abc", "abd") & LEqual (BUF, Buffer () { 1, 2, 3, 4 })) }

    /* Regions */
    Method (T040) { FB = 0xA Return (FA) }
    Method (T041) { FC = 0x123 Return (FC) }
    Method (T042) { W1 = 5 }
    Method (T043) { W0 = 5 }
    Method (T044) { LNG = Buffer () { 1, 2, 3 } Return (LNG) }
    Method (T045) { IX3 = 0x1122 }
    Method (T046) { BKF = 7 }
    Method (T047) { CreateWordField (BUF, 1, WRD) WRD = 0xBBAA Return (BUF) }
    Method (T048) { CreateField (BUF, 4, 8, NIB) Return (NIB) }
    Method (T049) { ANY = 1 AN1 = 2 }
    Method (T04A) { Local1 = NUM - 3 OperationRegion (SML, SystemIO, 0x70, Local1) Field (SML, ByteAcc, NoLock, Preserve) { Offset (1), IN1, 8, OUT1, 8 } Local0 = IN1 Return (OUT1) }
    DataTableRegion (TBL, "DSDT", "", "")
    Field (TBL, AnyAcc, NoLock, Preserve) { SIG, 32, LEN, 32, REV, 8 }
    Method (T04B) { Return (REV) }
    Method (T04C) { REV = 1 }

    /* Time, locks, events */
    Method (T050) { Local0 = Timer Sleep (20) Local1 = Timer Return ((Local1 - Local0) / 10000) }
    Method (T051) { Stall (50) Return (1) }
    Method (T052) { Acquire (LOW, 0xFFFF) Acquire (MTX, 0xFFFF) Release (MTX) Release (LOW) Return (1) }
    Method (T053) { Acquire (MTX, 0xFFFF) Acquire (LOW, 0xFFFF) Return (1) }
    Method (T054) { Release (MTX) }
    Method (T055) { Signal (EVT) Local0 = Wait (EVT, 0) Local1 = Wait (EVT, 5) Return (Local0 * 256 + (Local1 & 0xFF)) }
    Method (T056) { Wait (EVT, 0xFFFF) }
    Method (T057) { Notify (\_SB.DEV0, 0x81) Debug = "said" }
    Method (T058) { Return (_OSI ("Windows 2015") & LNot (_OSI ("Linux"))) }
    Method (T059) { Fatal (1, 2, 3) }
    Method (T05A) { Sleep (0x7FFFFFFF) }

    /* What tables rely on beyond the specification */
    Name (PKE, Package () { 0x77, "10", Buffer () { 1, 2 } })
    Method (PLUS, 1) { Return (Arg0 + 1) }
    Method (T060) { Local0 = PKE [0] Return (PLUS (Local0)) }
    Method (T061) { Local0 = PKE [1] Return (PLUS (Local0)) }
    Method (OVER, 1) { Arg0 = 5 Return (Arg0) }
    Method (T062) { Return (OVER (EVT) * 16 + OVER (\_SB.DEV0)) }
    Method (T063) { Return (ObjectType (EVT)) }
    Method (T064) { Name (TXT, "0321") TXT-- Return (TXT) }
    Method (T065) { Return (ConcatenateResTemplate (Buffer () { 0x22, 2, 0, 0x79, 0 }, Buffer () { 0x79 })) }
    Method (T066) { Return (ConcatenateResTemplate (Buffer () { 0x22, 2, 0, 0x79, 0 }, Buffer () { 0x22, 4, 0, 0x79, 0 })) }
}

DefinitionBlock ("", "DSDT", 2, "ZFORGE", "KINDS", 1)
{
    Name (NUM, 0x1234)
    Name (BIG, 0x123456789ABCDEF0)
    Name (STR, "text")
    Name (BUF, Buffer (6) { 1, 2, 3 })
    Name (PKG, Package (4) { 1, "a", \_SB, Package () { 2 } })
    Name (PKV, Package (NUM) { 1 })
    Alias (NUM, ALN)
    Mutex (MTX, 3)
    Event (EVT)
    Method (MTH, 2, Serialized) { Return (Add (Arg0, Arg1)) }
    OperationRegion (REG, SystemMemory, 0x1000, Add (0x10, 0x10))
    Field (REG, ByteAcc, NoLock, Preserve) { IDX, 8, DAT, 8, Offset (4), BNK, 4, , 4, AccessAs (WordAcc), WRD, 16 }
    IndexField (IDX, DAT, ByteAcc, NoLock, WriteAsOnes) { IXA, 3, IXB, 13 }
    BankField (REG, BNK, 2, DWordAcc, Lock, WriteAsZeros) { BKA, 32 }
    PowerResource (PWR, 1, 2) { Name (_STA, 1) }
    ThermalZone (THZ) { Name (_TZP, 100) }
    Processor (CPU0, 7, 0x410, 6) { Name (_UID, 7) }
    Device (\_SB.DEV0) { Name (_ADR, Zero) Device (IN00) { Name (_ADR, One) } }
    Scope (\_SB.DEV0) { Name (LATE, 5) }
    If (LEqual (NUM, 0x1234)) { Name (YES0, 1) } Else { Name (NO00, 1) }
    If (LGreater (NUM, 0x2000)) { Name (NO01, 1) } Else { Name (YES1, 1) }
}

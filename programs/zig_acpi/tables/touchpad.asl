// A touchpad on I2C, as laptops' tables have it: what _CRS and _DSM return is put together by _INI, which
// looks at the firmware's memory and writes the register of a pin. The interrupt list has the kinds around it.
DefinitionBlock ("touchpad.aml", "DSDT", 2, "ZIGFRG", "TOUCHPAD", 1)
{
    OperationRegion (GNVS, SystemMemory, 0x1000, 0x10)
    Field (GNVS, AnyAcc, Lock, Preserve) { OSYS, 16, TPDT, 8, GPDI, 32 }
    // The chipset's pins: device registers, at an address no firmware's map gives to memory.
    Method (OWNS, 1, Serialized)
    {
        Local0 = 0xFD6E0000 + ((Arg0 >> 5) << 2)
        OperationRegion (PREG, SystemMemory, Local0, 4)
        Field (PREG, DWordAcc, NoLock, Preserve) { TEMP, 32 }
        TEMP |= (1 << (Arg0 & 0x1F))
    }
    Name (UUID, ToUUID ("3cdff6f7-4267-4555-ad05-b30a3d8938de"))
    Scope (\_SB)
    {
        Method (_INI) { OSYS = 0x07DF }
        Device (GPI0) { Name (_HID, "ZFG0001") }
        Device (I2C1)
        {
            Name (_ADR, 0x00150001)
            Device (TPD0)
            {
                Name (HID2, 0)
                Name (_HID, "XXXX0000")
                Name (_CID, "PNP0C50")
                Name (SBFB, ResourceTemplate ()
                {
                    I2cSerialBusV2 (0x0000, ControllerInitiated, 100000, AddressingMode7Bit, "\\_SB.I2C1", 0x00, ResourceConsumer, BUS0, Exclusive, )
                })
                Name (SBFG, ResourceTemplate ()
                {
                    GpioInt (Level, ActiveLow, ExclusiveAndWake, PullDefault, 0x0000, "\\_SB.GPI0", 0x00, ResourceConsumer, , ) { 0x0000 }
                })
                CreateWordField (SBFB, BUS0._ADR, BADR)
                CreateDWordField (SBFB, BUS0._SPE, SPED)
                CreateWordField (SBFG, 0x17, INT1)
                Method (_INI)
                {
                    INT1 = GPDI & 0xFFFF
                    OWNS (GPDI)
                    If (TPDT == 1)
                    {
                        _HID = "ZFG2C00"
                        HID2 = 0x20
                        BADR = 0x2C
                        SPED = 400000
                    }
                }
                Method (_STA) { If (TPDT) { Return (0x0F) } Return (0) }
                Method (_CRS) { Return (ConcatenateResTemplate (SBFB, SBFG)) }
                Method (_DSM, 4, Serialized)
                {
                    If (Arg0 == ToUUID ("3cdff6f7-4267-4555-ad05-b30a3d8938de"))
                    {
                        If (Arg2 == 0) { Return (Buffer () { 0x03 }) }
                        If (Arg2 == 1) { Return (HID2) }
                    }
                    Return (Buffer () { 0 })
                }
            }
            Device (KIND)
            {
                Name (_HID, "ZFG0002")
                Name (_CRS, ResourceTemplate ()
                {
                    IO (Decode16, 0x60, 0x60, 1, 1)
                    Interrupt (ResourceConsumer, Edge, ActiveLow, Shared) { 33, 34 }
                    Memory32Fixed (ReadWrite, 0xFE000000, 0x1000)
                    GpioInt (Edge, ActiveBoth, Shared, PullUp, 0x64, "\\_SB.GPI0") { 5 }
                    GpioIo (Exclusive, PullUp, 0, 0, IoRestrictionNone, "\\_SB.GPI0") { 9 }
                    SpiSerialBusV2 (0, PolarityLow, FourWireMode, 8, ControllerInitiated, 1000000, ClockPolarityLow, ClockPhaseFirst, "\\_SB.I2C1")
                    I2cSerialBusV2 (0x0211, DeviceInitiated, 1000000, AddressingMode10Bit, "\\_SB.I2C1", , , , , RawDataBuffer () { 1, 2, 3 })
                })
            }
        }
    }
}

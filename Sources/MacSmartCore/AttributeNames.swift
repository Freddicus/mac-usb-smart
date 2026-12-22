// Generic SMART attribute names, used when smartmontools' drivedb.h isn't available.
// Vendors reuse IDs with different meanings (and raw-value units); drivedb.h has the
// per-model names (see DriveDB.swift).

public enum AttributeNames {
    public static func name(_ id: UInt8) -> String {
        table[id] ?? "Unknown_Attribute"
    }

    /// Raw formats for the few IDs where raw48 would mislead (as in smartctl's defaults).
    static let formats: [UInt8: RawFormat] = [
        3: .raw16Avg16, 5: .raw16Raw16, 9: .raw24Raw8, 190: .tempminmax, 194: .tempminmax, 196: .raw16Raw16,
    ]

    /// The generic table in the same shape as drivedb's DEFAULT entry.
    public static let builtinDefaults: Presets.Parsed = {
        var p = Presets.Parsed()
        for (id, name) in table { p.byID[Int(id)] = AttributeDef(name: name, format: formats[id] ?? .raw48) }
        return p
    }()

    static let table: [UInt8: String] = [
        1: "Raw_Read_Error_Rate",
        2: "Throughput_Performance",
        3: "Spin_Up_Time",
        4: "Start_Stop_Count",
        5: "Reallocated_Sector_Ct",
        7: "Seek_Error_Rate",
        9: "Power_On_Hours",
        10: "Spin_Retry_Count",
        12: "Power_Cycle_Count",
        160: "Uncorrectable_Error_Cnt",
        161: "Valid_Spare_Block_Cnt",
        163: "Initial_Bad_Block_Count",
        164: "Total_Erase_Count",
        165: "Max_Erase_Count",
        166: "Min_Erase_Count",
        167: "Average_Erase_Count",
        168: "Max_Erase_Count_of_Spec",
        169: "Remaining_Lifetime_Perc",
        170: "Grown_Failing_Block_Ct",
        171: "Program_Fail_Count",
        172: "Erase_Fail_Count",
        173: "Wear_Leveling_Count",
        174: "Unexpect_Power_Loss_Ct",
        175: "Program_Fail_Count_Chip",
        176: "Erase_Fail_Count_Chip",
        177: "Wear_Leveling_Count",
        178: "Used_Rsvd_Blk_Cnt_Chip",
        179: "Used_Rsvd_Blk_Cnt_Tot",
        180: "Unused_Rsvd_Blk_Cnt_Tot",
        181: "Program_Fail_Cnt_Total",
        182: "Erase_Fail_Count_Total",
        183: "Runtime_Bad_Block",
        184: "End-to-End_Error",
        187: "Reported_Uncorrect",
        188: "Command_Timeout",
        190: "Airflow_Temperature_Cel",
        192: "Power-Off_Retract_Count",
        194: "Temperature_Celsius",
        195: "Hardware_ECC_Recovered",
        196: "Reallocated_Event_Count",
        197: "Current_Pending_Sector",
        198: "Offline_Uncorrectable",
        199: "UDMA_CRC_Error_Count",
        202: "Perc_Rated_Life_Used",
        206: "Write_Error_Rate",
        231: "SSD_Life_Left",
        232: "Available_Reservd_Space",
        233: "Media_Wearout_Indicator",
        241: "Total_LBAs_Written",
        242: "Total_LBAs_Read",
        245: "TLC_Writes_32MiB",
    ]
}

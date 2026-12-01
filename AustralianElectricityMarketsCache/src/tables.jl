# ── Table specifications ─────────────────────────────────────────────────────

"""
    TABLE_SPECS

The ordered specifications of every supported NEMWEB table: name, cached columns, sort columns, partitions and
month filter. Adding a table means adding one entry here; [`TABLE_SPECS_BY_NAME`](@ref) is derived from it.
"""
const TABLE_SPECS = [
    (
        name = "DISPATCHREGIONSUM",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "INTERVENTION", "REGIONID", "TOTALDEMAND", "DEMANDFORECAST",
            "DISPATCHABLELOAD", "INITIALSUPPLY", "SS_SOLAR_AVAILABILITY",
            "SS_WIND_AVAILABILITY", "SS_SOLAR_UIGF", "SS_WIND_UIGF", "AVAILABLEGENERATION", "AVAILABLELOAD",
        ],
        sort_by = ["SETTLEMENTDATE", "REGIONID"],
    ),
    (
        name = "DISPATCHLOAD",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "INTERVENTION", "DUID", "DISPATCHMODE", "DISPATCHMODETIME", "AGCSTATUS", "INITIALMW",
            "TOTALCLEARED", "RAMPDOWNRATE", "RAMPUPRATE", "AVAILABILITY",
            "RAISEREGENABLEMENTMAX", "RAISEREGENABLEMENTMIN",
            "LOWERREGENABLEMENTMAX", "LOWERREGENABLEMENTMIN", "SEMIDISPATCHCAP",
            "LOWER5MIN", "LOWER60SEC", "LOWER6SEC", "LOWER1SEC",
            "RAISE5MIN", "RAISE60SEC", "RAISE6SEC", "RAISE1SEC",
            "LOWERREG", "RAISEREG", "RAISEREGAVAILABILITY", "LOWERREGAVAILABILITY",
            "RAISE6SECACTUALAVAILABILITY", "RAISE1SECACTUALAVAILABILITY",
            "RAISE60SECACTUALAVAILABILITY", "RAISE5MINACTUALAVAILABILITY",
            "RAISEREGACTUALAVAILABILITY", "LOWER6SECACTUALAVAILABILITY",
            "LOWER1SECACTUALAVAILABILITY", "LOWER60SECACTUALAVAILABILITY",
            "LOWER5MINACTUALAVAILABILITY", "LOWERREGACTUALAVAILABILITY", "UIGF",
            "RAISE6SECFLAGS", "RAISE60SECFLAGS", "RAISE5MINFLAGS", "RAISEREGFLAGS",
            "LOWER6SECFLAGS", "LOWER60SECFLAGS", "LOWER5MINFLAGS", "LOWERREGFLAGS",
        ],
        sort_by = ["SETTLEMENTDATE", "DUID"],
    ),
    (
        name = "DISPATCHPRICE",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "INTERVENTION", "REGIONID", "RRP", "ROP", "APCFLAG",
            "RAISE6SECRRP", "RAISE1SECRRP", "RAISE60SECRRP", "RAISE5MINRRP", "RAISEREGRRP",
            "LOWER6SECRRP", "LOWER1SECRRP", "LOWER60SECRRP", "LOWER5MINRRP", "LOWERREGRRP",
            "RAISE6SECROP", "RAISE1SECROP", "RAISE60SECROP", "RAISE5MINROP", "RAISEREGROP",
            "LOWER6SECROP", "LOWER1SECROP", "LOWER60SECROP", "LOWER5MINROP", "LOWERREGROP",
            "RAISE6SECAPCFLAG", "RAISE1SECAPCFLAG", "RAISE60SECAPCFLAG", "RAISE5MINAPCFLAG",
            "RAISEREGAPCFLAG",
            "LOWER6SECAPCFLAG", "LOWER1SECAPCFLAG", "LOWER60SECAPCFLAG", "LOWER5MINAPCFLAG",
            "LOWERREGAPCFLAG",
        ],
        sort_by = ["SETTLEMENTDATE", "REGIONID"],
    ),
    (
        name = "DISPATCH_FCAS_REQ",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "INTERVENTION", "GENCONID", "REGIONID", "BIDTYPE",
            "GENCONEFFECTIVEDATE", "GENCONVERSIONNO", "MARGINALVALUE", "LASTCHANGED",
            "BASE_COST", "ADJUSTED_COST", "ESTIMATED_CMPF", "ESTIMATED_CRMPF",
            "RECOVERY_FACTOR_CMPF", "RECOVERY_FACTOR_CRMPF",
        ],
        sort_by = ["SETTLEMENTDATE", "RUNNO", "INTERVENTION", "REGIONID", "BIDTYPE", "GENCONID"],
    ),
    # AEMO retired DISPATCH_FCAS_REQ after the 2025-05 archive month and split it in two
    # (last published 202505; 202506 onward 404s under both the PUBLIC_DVD and
    # PUBLIC_ARCHIVE naming patterns). DISPATCH_FCAS_REQ_CONSTRAINT is the successor
    # carrying the per-(region, service) rows; it renames GENCONID -> CONSTRAINTID and
    # SETTLEMENTDATE -> INTERVAL_DATETIME, drops INTERVENTION and the
    # GENCONEFFECTIVEDATE/GENCONVERSIONNO version-pinning pair, and adds LHS/RHS/RRP and
    # the enablement and FPP cost columns. Readers union the two - see
    # `read_constraint_fcas_requirements`. AEMO's monthly archive for this table is
    # cumulative (every row since 2024-12-09), so `month_filter_column` scopes each
    # cached partition back down to its own archive month.
    (
        name = "DISPATCH_FCAS_REQ_CONSTRAINT",
        columns = [
            "RUN_DATETIME", "RUNNO", "INTERVAL_DATETIME", "CONSTRAINTID", "REGIONID",
            "BIDTYPE", "LHS", "RHS", "MARGINALVALUE", "RRP", "REGIONAL_ENABLEMENT",
            "CONSTRAINT_ENABLEMENT", "REGION_BASE_COST", "BASE_COST", "ADJUSTED_COST",
            "P_REGULATION",
        ],
        sort_by = ["INTERVAL_DATETIME", "RUNNO", "REGIONID", "BIDTYPE", "CONSTRAINTID"],
        month_filter_column = "INTERVAL_DATETIME",
    ),
    (
        name = "DISPATCH_FCAS_REQ_RUN",
        columns = ["RUN_DATETIME", "RUNNO", "LASTCHANGED"],
        sort_by = ["RUN_DATETIME", "RUNNO"],
    ),
    (
        name = "DUDETAILSUMMARY",
        columns = [
            "DUID", "START_DATE", "END_DATE", "DISPATCHTYPE", "CONNECTIONPOINTID",
            "REGIONID", "STATIONID", "TRANSMISSIONLOSSFACTOR", "STARTTYPE",
            "DISTRIBUTIONLOSSFACTOR", "MINIMUM_ENERGY_PRICE", "MAXIMUM_ENERGY_PRICE",
            "SCHEDULE_TYPE", "MIN_RAMP_RATE_UP", "MIN_RAMP_RATE_DOWN",
            "MAX_RAMP_RATE_UP", "MAX_RAMP_RATE_DOWN", "IS_AGGREGATED",
            "LOAD_MINIMUM_ENERGY_PRICE", "LOAD_MAXIMUM_ENERGY_PRICE",
            "LOAD_MIN_RAMP_RATE_UP", "LOAD_MIN_RAMP_RATE_DOWN",
            "LOAD_MAX_RAMP_RATE_UP", "LOAD_MAX_RAMP_RATE_DOWN", "SECONDARY_TLF",
            "DISPATCHSUBTYPE",
        ],
        sort_by = ["END_DATE", "REGIONID", "DUID"],
    ),
    (
        name = "DUDETAIL",
        columns = [
            "DUID", "EFFECTIVEDATE", "VERSIONNO", "CONNECTIONPOINTID", "VOLTLEVEL",
            "REGISTEREDCAPACITY", "AGCCAPABILITY", "DISPATCHTYPE", "MAXCAPACITY",
            "STARTTYPE", "NORMALLYONFLAG", "SPINNINGRESERVEFLAG", "INTERMITTENTFLAG",
            "SEMISCHEDULE_FLAG", "MAXRATEOFCHANGEUP", "MAXRATEOFCHANGEDOWN", "ADG_ID",
            "MINCAPACITY", "REGISTEREDMINCAPACITY", "MAXRATEOFCHANGEUP_LOAD",
            "MAXRATEOFCHANGEDOWN_LOAD", "MAXSTORAGECAPACITY",
            "STORAGEIMPORTEFFICIENCYFACTOR", "STORAGEEXPORTEFFICIENCYFACTOR",
            "MIN_RAMP_RATE_UP", "MIN_RAMP_RATE_DOWN",
            "LOAD_MIN_RAMP_RATE_UP", "LOAD_MIN_RAMP_RATE_DOWN", "AGGREGATED",
        ],
        sort_by = ["VERSIONNO", "DUID", "EFFECTIVEDATE"],
    ),
    (
        name = "BIDDAYOFFER_D",
        columns = [
            "DUID", "SETTLEMENTDATE", "BIDTYPE", "DIRECTION", "VERSIONNO",
            "PARTICIPANTID", "DAILYENERGYCONSTRAINT",
            "PRICEBAND1", "PRICEBAND2", "PRICEBAND3", "PRICEBAND4", "PRICEBAND5",
            "PRICEBAND6", "PRICEBAND7", "PRICEBAND8", "PRICEBAND9", "PRICEBAND10",
            "MINIMUMLOAD", "T1", "T2", "T3", "T4", "NORMALSTATUS", "ENTRYTYPE",
        ],
        sort_by = ["SETTLEMENTDATE", "DUID", "VERSIONNO", "BIDTYPE", "DIRECTION"],
    ),
    # Every rebid version of each daily offer, ENERGY only: the fast-start profile and minimum load
    # in force at an interval are those of the version whose OFFERDATE is the period offer's LASTCHANGED.
    (
        name = "BIDDAYOFFER",
        columns = [
            "DUID", "SETTLEMENTDATE", "OFFERDATE", "VERSIONNO", "BIDTYPE", "DIRECTION",
            "MINIMUMLOAD", "T1", "T2", "T3", "T4", "ENTRYTYPE",
        ],
        sort_by = ["SETTLEMENTDATE", "DUID", "DIRECTION", "OFFERDATE"],
        row_filter = "BIDTYPE" => "ENERGY",
    ),
    (
        name = "BIDPEROFFER_D",
        columns = [
            "DUID", "SETTLEMENTDATE", "BIDTYPE", "DIRECTION", "VERSIONNO",
            "INTERVAL_DATETIME", "MAXAVAIL", "FIXEDLOAD", "ROCUP", "ROCDOWN",
            "ENABLEMENTMIN", "ENABLEMENTMAX", "LOWBREAKPOINT", "HIGHBREAKPOINT",
            "BANDAVAIL1", "BANDAVAIL2", "BANDAVAIL3", "BANDAVAIL4", "BANDAVAIL5",
            "BANDAVAIL6", "BANDAVAIL7", "BANDAVAIL8", "BANDAVAIL9", "BANDAVAIL10",
            "ENERGYLIMIT", "LASTCHANGED",
        ],
        sort_by = ["SETTLEMENTDATE", "DUID", "INTERVAL_DATETIME", "BIDTYPE", "DIRECTION"],
    ),
    (
        name = "STATION",
        columns = [
            "STATIONID", "STATIONNAME", "ADDRESS1", "ADDRESS2", "ADDRESS3",
            "ADDRESS4", "CITY", "STATE", "POSTCODE",
        ],
        sort_by = ["STATIONID"],
    ),
    (
        name = "DUALLOC",
        columns = ["DUID", "GENSETID", "LASTCHANGED", "VERSIONNO"],
        sort_by = ["DUID", "GENSETID", "LASTCHANGED", "VERSIONNO"],
    ),
    (
        name = "GENUNITS",
        columns = [
            "GENSETID", "STATIONID", "VOLTLEVEL", "DISPATCHTYPE", "STARTTYPE",
            "NORMALSTATUS", "MAXCAPACITY", "GENSETTYPE", "GENSETNAME", "LOWERREG",
            "CO2E_EMISSIONS_FACTOR", "CO2E_ENERGY_SOURCE", "CO2E_DATA_SOURCE",
            "MINCAPACITY", "REGISTEREDMINCAPACITY", "LASTCHANGED",
        ],
        sort_by = ["STATIONID", "GENSETID"],
    ),
    (
        name = "DISPATCHCONSTRAINT",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "CONSTRAINTID", "DISPATCHINTERVAL",
            "INTERVENTION", "RHS", "MARGINALVALUE", "VIOLATIONDEGREE",
            "LHS", "GENCONID_EFFECTIVEDATE", "GENCONID_VERSIONNO", "LASTCHANGED",
            "CONFIDENTIAL_TO", "DUID",
        ],
        sort_by = ["SETTLEMENTDATE", "RUNNO", "CONSTRAINTID", "INTERVENTION"],
    ),
    (
        name = "SPDCONNECTIONPOINTCONSTRAINT",
        columns = [
            "CONNECTIONPOINTID", "EFFECTIVEDATE", "VERSIONNO",
            "GENCONID", "PERIODID", "FACTOR", "BIDTYPE", "LASTCHANGED",
        ],
        sort_by = ["CONNECTIONPOINTID", "EFFECTIVEDATE", "VERSIONNO", "GENCONID", "PERIODID", "BIDTYPE"],
    ),
    (
        name = "GENCONDATA",
        columns = [
            "GENCONID", "EFFECTIVEDATE", "VERSIONNO", "DESCRIPTION",
            "GENERICCONSTRAINTWEIGHT", "CONSTRAINTTYPE", "LASTCHANGED",
            "CONSTRAINTVALUE", "STATUS", "AUTHORISEDDATE", "AUTHORISEDBY",
            "DYNAMICRHS", "DISPATCH", "PREDISPATCH", "STPASA", "MTPASA",
            "IMPACT", "SOURCE", "LIMITTYPE", "REASON", "MODIFICATIONS",
            "ADDITIONALNOTES", "P5MIN_SCOPE_OVERRIDE", "LRC", "LOR",
            "FORCE_SCADA", "SYSTEMSECURITY", "SSM_REGIONID", "SSM_GROUPID",
        ],
        sort_by = ["GENCONID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "DISPATCHINTERCONNECTORRES",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "INTERCONNECTORID", "DISPATCHINTERVAL",
            "INTERVENTION", "METEREDMWFLOW", "MWFLOW", "MWLOSSES",
            "MARGINALVALUE", "VIOLATIONDEGREE", "EXPORTLIMIT", "IMPORTLIMIT",
            "FCASEXPORTLIMIT", "FCASIMPORTLIMIT",
        ],
        sort_by = [
            "SETTLEMENTDATE", "RUNNO", "INTERCONNECTORID",
            "DISPATCHINTERVAL", "INTERVENTION",
        ],
    ),
    (
        name = "DISPATCH_UNIT_SCADA",
        columns = ["SETTLEMENTDATE", "DUID", "SCADAVALUE"],
        sort_by = ["SETTLEMENTDATE", "DUID"],
    ),
    (
        name = "STADUALLOC",
        columns = ["DUID", "EFFECTIVEDATE", "STATIONID", "VERSIONNO"],
        sort_by = ["DUID", "EFFECTIVEDATE", "STATIONID", "VERSIONNO"],
    ),
    (
        name = "SPDREGIONCONSTRAINT",
        columns = ["REGIONID", "EFFECTIVEDATE", "VERSIONNO", "GENCONID", "BIDTYPE", "FACTOR", "LASTCHANGED"],
        sort_by = ["REGIONID", "GENCONID", "EFFECTIVEDATE", "VERSIONNO", "BIDTYPE"],
    ),
    (
        name = "SPDINTERCONNECTORCONSTRAINT",
        columns = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO", "GENCONID", "FACTOR", "LASTCHANGED"],
        sort_by = ["INTERCONNECTORID", "GENCONID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "GENCONSET",
        columns = [
            "GENCONSETID", "EFFECTIVEDATE", "VERSIONNO", "GENCONID",
            "GENCONEFFDATE", "GENCONVERSIONNO", "LASTCHANGED",
        ],
        sort_by = ["GENCONSETID", "EFFECTIVEDATE", "VERSIONNO", "GENCONID"],
    ),
    (
        name = "GENCONSETINVOKE",
        columns = [
            "INVOCATION_ID", "STARTDATE", "STARTPERIOD", "GENCONSETID",
            "ENDDATE", "ENDPERIOD", "STARTAUTHORISEDBY", "ENDAUTHORISEDBY",
            "INTERVENTION", "ASCONSTRAINTTYPE", "LASTCHANGED",
            "STARTINTERVALDATETIME", "ENDINTERVALDATETIME", "SYSTEMNORMAL",
        ],
        sort_by = ["INVOCATION_ID"],
    ),
    (
        name = "GENCONSETTRK",
        columns = [
            "GENCONSETID", "EFFECTIVEDATE", "VERSIONNO", "DESCRIPTION",
            "AUTHORISEDBY", "AUTHORISEDDATE", "LASTCHANGED",
            "COVERAGE", "MODIFICATIONS", "SYSTEMNORMAL", "OUTAGE",
        ],
        sort_by = ["GENCONSETID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "INTERCONNECTOR",
        columns = ["INTERCONNECTORID", "REGIONFROM", "REGIONTO"],
        sort_by = ["INTERCONNECTORID"],
    ),
    (
        name = "INTERCONNECTORCONSTRAINT",
        columns = [
            "INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO",
            "FROMREGIONLOSSSHARE", "ICTYPE", "LOSSCONSTANT", "LOSSFLOWCOEFFICIENT",
            "IMPORTLIMIT", "EXPORTLIMIT", "MAXMWIN", "MAXMWOUT",
        ],
        sort_by = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "LOSSMODEL",
        columns = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO", "LOSSSEGMENT", "MWBREAKPOINT"],
        sort_by = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO", "LOSSSEGMENT"],
    ),
    (
        name = "LOSSFACTORMODEL",
        columns = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO", "REGIONID", "DEMANDCOEFFICIENT"],
        sort_by = ["INTERCONNECTORID", "EFFECTIVEDATE", "VERSIONNO", "REGIONID"],
    ),
    (
        name = "MNSP_INTERCONNECTOR",
        columns = [
            "INTERCONNECTORID", "LINKID", "EFFECTIVEDATE", "VERSIONNO",
            "FROMREGION", "TOREGION", "FROM_REGION_TLF", "TO_REGION_TLF",
            "LHSFACTOR", "MAXCAPACITY",
        ],
        sort_by = ["INTERCONNECTORID", "LINKID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "MNSP_DAYOFFER",
        columns = [
            "SETTLEMENTDATE", "OFFERDATE", "VERSIONNO", "PARTICIPANTID", "LINKID",
            "ENTRYTYPE", "PRICEBAND1", "PRICEBAND2", "PRICEBAND3", "PRICEBAND4",
            "PRICEBAND5", "PRICEBAND6", "PRICEBAND7", "PRICEBAND8", "PRICEBAND9",
            "PRICEBAND10", "LASTCHANGED", "MR_FACTOR",
        ],
        sort_by = ["SETTLEMENTDATE", "LINKID", "VERSIONNO", "OFFERDATE", "PARTICIPANTID"],
    ),
    (
        name = "MNSP_BIDOFFERPERIOD",
        columns = [
            "TRADINGDATE", "OFFERDATETIME", "LINKID", "PERIODID", "MAXAVAIL", "FIXEDLOAD",
            "RAMPUPRATE", "BANDAVAIL1", "BANDAVAIL2", "BANDAVAIL3", "BANDAVAIL4",
            "BANDAVAIL5", "BANDAVAIL6", "BANDAVAIL7", "BANDAVAIL8", "BANDAVAIL9",
            "BANDAVAIL10", "PASAAVAILABILITY", "RECALL_PERIOD",
        ],
        sort_by = ["TRADINGDATE", "LINKID", "OFFERDATETIME", "PERIODID"],
    ),
    (
        name = "DISPATCH_MNSPBIDTRK",
        columns = [
            "SETTLEMENTDATE", "RUNNO", "PARTICIPANTID", "LINKID", "OFFERSETTLEMENTDATE",
            "OFFEREFFECTIVEDATE", "OFFERVERSIONNO", "LASTCHANGED",
        ],
        sort_by = ["SETTLEMENTDATE", "RUNNO", "LINKID", "PARTICIPANTID"],
    ),
    (
        name = "PARTICIPANT",
        columns = [
            "PARTICIPANTID", "PARTICIPANTCLASSID", "NAME", "DESCRIPTION",
            "ACN", "PRIMARYBUSINESS", "LASTCHANGED",
        ],
        sort_by = ["PARTICIPANTID"],
    ),
    (
        name = "STATIONOPERATINGSTATUS",
        columns = ["EFFECTIVEDATE", "STATIONID", "VERSIONNO", "STATUS"],
        sort_by = ["STATIONID", "EFFECTIVEDATE", "VERSIONNO"],
    ),
    (
        name = "STATIONOWNER",
        columns = ["EFFECTIVEDATE", "PARTICIPANTID", "STATIONID", "VERSIONNO"],
        sort_by = ["STATIONID", "EFFECTIVEDATE", "VERSIONNO", "PARTICIPANTID"],
    ),
]


"The entries of [`TABLE_SPECS`](@ref) keyed by table `Symbol`."
const TABLE_SPECS_BY_NAME = Dict(Symbol(spec.name) => spec for spec in TABLE_SPECS)


# ── AEMDB-based lookup and populate: public API ─────────────────────────────

"""
    get_table(db::AEMDB, table_name::Symbol) -> DataSource

Build the `DataSource` for `table_name`, rooted at `db.config.hive_location`.
Available tables are listed in `TABLE_SPECS` / `list_available_tables()`.
"""
function get_table(db::AEMDB, table_name::Symbol)::DataSource
    spec = get(TABLE_SPECS_BY_NAME, table_name) do
        throw(ArgumentError("Table $table_name not found. Available: $(list_available_tables())"))
    end
    return DataSource(
        spec.name, spec.columns, db.config;
        table_sort_by = spec.sort_by,
        month_filter_column = get(spec, :month_filter_column, nothing),
        row_filter = get(spec, :row_filter, nothing),
    )
end


"""
    list_available_tables() -> Vector{String}

List all NEMWEB tables known to `TABLE_SPECS`.

# Examples
```julia
tables = list_available_tables()
println("Available tables: \$tables")
```
"""
list_available_tables()::Vector{String} = [spec.name for spec in TABLE_SPECS]

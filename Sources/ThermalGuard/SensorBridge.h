// SensorBridge.h - read-only C access to the two temperature sources that
// need C structs: the AppleSMC user client and the NVMe SMART plug-in.
// Swift decodes and validates every value (Temperature.swift); this layer
// only returns raw bytes, so the decoding is covered by unit tests.
#ifndef THERMALGUARD_SENSOR_BRIDGE_H
#define THERMALGUARD_SENSOR_BRIDGE_H

#include <stdint.h>

typedef struct {
    uint32_t dataType;   // FourCC, e.g. 'sp78', 'flt '
    uint32_t dataSize;
    uint8_t bytes[32];
} TGSMCValue;

/// Reads one SMC key (4 characters). Returns 0 on success, nonzero when the
/// SMC, the key or its value is unavailable.
int tg_smc_read(const char *key, TGSMCValue *out);

typedef struct {
    int kelvin;          // NVMe composite temperature, raw Kelvin (0 = not reported)
    char model[64];
} TGNVMeTemp;

/// Reads the composite temperature of up to `max` SMART-capable NVMe
/// drives. Returns how many entries were filled, or -1 if storage services
/// could not be enumerated.
int tg_nvme_temperatures(TGNVMeTemp *out, int max);

#endif

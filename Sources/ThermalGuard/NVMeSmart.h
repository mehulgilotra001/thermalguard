#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One read-only NVMe SMART snapshot.
/// No device writes, no power calls, no administrator rights.
@interface TGSmartReading : NSObject
@property (nonatomic) BOOL available;         // YES only with a valid composite temperature
@property (nonatomic) double celsius;         // valid only when available
@property (nonatomic) unsigned rawKelvin;
@property (nonatomic, copy) NSString *model;  // product name only; never a serial number
@property (nonatomic, copy) NSString *status; // short human-readable detail
@end

/// Reads the composite temperature from the SSD's own NVMe SMART health log.
TGSmartReading *TGReadSSDTemperature(void);

/// Pure decode and service-selection fixtures. YES when every fixture passes.
BOOL TGSmartDecodeSelfTest(void);

NS_ASSUME_NONNULL_END

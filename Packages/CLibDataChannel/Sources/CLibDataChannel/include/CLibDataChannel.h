#ifndef CLIBDATACHANNEL_UMBRELLA_H
#define CLIBDATACHANNEL_UMBRELLA_H

#include <stdbool.h>
#include <stdint.h>

#ifndef RTC_STATIC
#define RTC_STATIC 1
#endif
#ifndef RTC_ENABLE_WEBSOCKET
#define RTC_ENABLE_WEBSOCKET 0
#endif
#ifndef RTC_ENABLE_MEDIA
#define RTC_ENABLE_MEDIA 0
#endif

#include "rtc/rtc.h"

#endif // CLIBDATACHANNEL_UMBRELLA_H

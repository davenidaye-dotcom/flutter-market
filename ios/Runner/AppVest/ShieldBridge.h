#import <Foundation/Foundation.h>

int ShieldInit(NSString *accessKey, NSString *uuid);
int ShieldLocalPort(char *ipOut, int ipLen, int *portOut, NSString *host, int remotePort);
int ShieldStop(void);
int ShieldReinit(void);

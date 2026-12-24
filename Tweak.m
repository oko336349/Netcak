#import <UIKit/UIKit.h>
#import <Network/Network.h>
#import <sys/socket.h>
#import <sys/select.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/ip.h>
#import <QuartzCore/QuartzCore.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <unistd.h>
#import <mach/mach.h>
#import <os/proc.h>

typedef NSString *(^NTAction)(void);
static NSArray *F(NSString *name, NTAction a) { return @[name, [a copy]]; }
static double Now(void) { return CACurrentMediaTime() * 1000.0; }
static void Main(dispatch_block_t b) { dispatch_async(dispatch_get_main_queue(), b); }

#pragma mark - Network helpers

// زمن فتح اتصال TCP بالملي ثانية، و -1 عند الفشل
static double TCPPing(NSString *host) {
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host.UTF8String, "443", &hints, &res) != 0) return -1;
    int s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    double ms = -1;
    if (s >= 0 && s < FD_SETSIZE) {
        fcntl(s, F_SETFL, O_NONBLOCK);
        double t = Now();
        connect(s, res->ai_addr, res->ai_addrlen);
        fd_set w; FD_ZERO(&w); FD_SET(s, &w);
        struct timeval tv = {2, 0};
        int err = 0; socklen_t len = sizeof(err);
        if (select(s + 1, NULL, &w, NULL, &tv) == 1 &&
            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0)
            ms = Now() - t;
    }
    if (s >= 0) close(s);
    freeaddrinfo(res);
    return ms;
}

static NSString *PingSeries(NSString *host, int count) {
    double sum = 0, jitter = 0, last = -1; int ok = 0, diffs = 0;
    for (int i = 0; i < count; i++) {
        double ms = TCPPing(host);
        if (ms >= 0) {
            sum += ms; ok++;
            if (last >= 0) { jitter += fabs(ms - last); diffs++; }
            last = ms;
        }
        usleep(150000);
    }
    if (!ok) return @"فشل الاتصال";
    return [NSString stringWithFormat:@"البنق: %.0f ms\nالتذبذب: %.1f ms\nمحاولات فاشلة: %d%%",
            sum / ok, diffs ? jitter / diffs : 0, (count - ok) * 100 / count];
}

static double DNSQuery(const char *server) {
    uint8_t q[] = {0x12,0x34,1,0,0,1,0,0,0,0,0,0, 5,'a','p','p','l','e',3,'c','o','m',0, 0,1,0,1};
    uint8_t r[512];
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return -1;
    struct timeval tv = {2, 0};
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET; a.sin_port = htons(53);
    inet_pton(AF_INET, server, &a.sin_addr);
    double t = Now(), ms = -1;
    if (connect(s, (struct sockaddr *)&a, sizeof(a)) == 0 &&
        send(s, q, sizeof(q), 0) > 0 && recv(s, r, sizeof(r), 0) > 12) ms = Now() - t;
    close(s);
    return ms;
}

// يرجع السرعة بالميغابت/ثانية
static double Transfer(BOOL upload) {
    NSUInteger bytes = upload ? 4000000 : 10000000;
    NSString *u = upload ? @"https://speed.cloudflare.com/__up"
        : [NSString stringWithFormat:@"https://speed.cloudflare.com/__down?bytes=%lu", (unsigned long)bytes];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    req.timeoutInterval = 30;
    if (upload) { req.HTTPMethod = @"POST"; req.HTTPBody = [NSMutableData dataWithLength:bytes]; }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block double result = -1;
    double t = Now();
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (!e && [(NSHTTPURLResponse *)r statusCode] == 200)
            result = bytes * 8.0 / ((Now() - t) / 1000.0) / 1e6;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return result;
}

static NSString *Speed(BOOL upload) {
    dispatch_group_t g = dispatch_group_create();
    NSLock *lock = [NSLock new];
    __block double total = 0;
    for (int i = 0; i < 4; i++)
        dispatch_group_async(g, dispatch_get_global_queue(0, 0), ^{
            double m = Transfer(upload);
            [lock lock]; total += MAX(0, m); [lock unlock];
        });
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    return total <= 0 ? @"فشل الاختبار" : [NSString stringWithFormat:@"%.1f Mbps", total];
}

static NSString *Bufferbloat(void) {
    double idle = TCPPing(@"1.1.1.1");
    dispatch_group_t g = dispatch_group_create();
    dispatch_group_async(g, dispatch_get_global_queue(0, 0), ^{ Transfer(NO); });
    double worst = -1;
    do {
        usleep(200000);
        worst = MAX(worst, TCPPing(@"1.1.1.1"));
    } while (dispatch_group_wait(g, DISPATCH_TIME_NOW) != 0);
    if (idle < 0 || worst < 0) return @"فشل الاختبار";
    double add = MAX(0, worst - idle);
    NSString *grade = add < 30 ? @"A" : add < 60 ? @"B" : add < 200 ? @"C" : @"D";
    return [NSString stringWithFormat:@"بدون ضغط: %.0f ms\nأثناء التحميل: %.0f ms\nالتقييم: %@", idle, worst, grade];
}

static NSString *Interfaces(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return @"غير متاح";
    NSMutableString *out = [NSMutableString string];
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        NSString *n = @(i->ifa_name);
        if (!i->ifa_addr || !(i->ifa_flags & IFF_UP)) continue;
        if (!([n hasPrefix:@"en"] || [n hasPrefix:@"pdp_ip"] || [n hasPrefix:@"utun"])) continue;
        NSString *kind = [n isEqual:@"en0"] ? @"Wi-Fi" : [n hasPrefix:@"pdp"] ? @"خلوي" : [n hasPrefix:@"utun"] ? @"نفق/VPN" : @"شبكة";
        if (i->ifa_addr->sa_family == AF_INET) {
            char ip[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, ip, sizeof(ip));
            [out appendFormat:@"%@ (%@): %s\n", kind, n, ip];
        } else if (i->ifa_addr->sa_family == AF_LINK && i->ifa_data) {
            [out appendFormat:@"%@ (%@) MTU: %u\n", kind, n, ((struct if_data *)i->ifa_data)->ifi_mtu];
        }
    }
    freeifaddrs(list);
    return out.length ? out : @"لا توجد واجهة فعالة";
}

#pragma mark - Device, DNS profile, watchdog

static NSString *Device(void) {
    task_vm_info_data_t info; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
    double used = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &c) == KERN_SUCCESS
        ? info.phys_footprint / 1048576.0 : 0;
    NSProcessInfo *p = NSProcessInfo.processInfo;
    NSArray *heat = @[@"طبيعية", @"دافئة", @"حارة", @"حرجة"];
    return [NSString stringWithFormat:@"iOS: %@\nالأنوية: %lu\nالذاكرة الكلية: %.1f GB\nذاكرة التطبيق: %.0f MB\nالمتاح للتطبيق: %.0f MB\nالحرارة: %@\nوضع توفير الطاقة: %@",
        p.operatingSystemVersionString, (unsigned long)p.activeProcessorCount, p.physicalMemory / 1073741824.0,
        used, os_proc_available_memory() / 1048576.0, heat[p.thermalState], p.lowPowerModeEnabled ? @"مفعل" : @"متوقف"];
}

static UIViewController *Top(void) {
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) win = w;
    if (!win) win = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void Share(id item) {
    Main(^{
        UIViewController *top = Top();
        UIActivityViewController *a = [[UIActivityViewController alloc] initWithActivityItems:@[item] applicationActivities:nil];
        a.popoverPresentationController.sourceView = top.view;
        a.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
        [top presentViewController:a animated:YES completion:nil];
    });
}

// ملف تعريف DoH: يثبته المستخدم يدوياً من الإعدادات
static NSString *DNSProfile(NSString *name, NSString *url) {
    NSString *ident = [@"nettoolbox.dns." stringByAppendingString:name.lowercaseString];
    NSDictionary *dns = @{@"PayloadType": @"com.apple.dnsSettings.managed", @"PayloadVersion": @1,
        @"PayloadIdentifier": [ident stringByAppendingString:@".settings"], @"PayloadUUID": NSUUID.UUID.UUIDString,
        @"PayloadDisplayName": name, @"DNSSettings": @{@"DNSProtocol": @"HTTPS", @"ServerURL": url}};
    NSDictionary *root = @{@"PayloadType": @"Configuration", @"PayloadVersion": @1, @"PayloadIdentifier": ident,
        @"PayloadUUID": NSUUID.UUID.UUIDString, @"PayloadDisplayName": [name stringByAppendingString:@" DNS"],
        @"PayloadContent": @[dns]};
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[name stringByAppendingString:@".mobileconfig"]];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:root format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    if (![data writeToFile:path atomically:YES]) return @"تعذر إنشاء الملف";
    Share([NSURL fileURLWithPath:path]);
    return nil;
}

static nw_path_monitor_t monitor;
static NSMutableArray<NSString *> *events;
static NSString *Watchdog(void) {
    @synchronized (UIApplication.class) {
        if (monitor) {
            nw_path_monitor_cancel(monitor); monitor = nil;
            return events.count ? [events componentsJoinedByString:@"\n"] : @"لا توجد تغييرات";
        }
        events = [NSMutableArray array];
        monitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(monitor, dispatch_get_global_queue(0, 0));
        nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
            BOOL up = nw_path_get_status(path) == nw_path_status_satisfied;
            NSString *t = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
            @synchronized (UIApplication.class) {
                [events addObject:[NSString stringWithFormat:@"%@ %@", t, up ? @"متصل" : @"منقطع"]];
            }
        });
        nw_path_monitor_start(monitor);
        return @"بدأت المراقبة. اضغط مرة ثانية للإيقاف وعرض السجل.";
    }
}

#pragma mark - Extra features

// بنق ICMP (مسموح على iOS بدون صلاحيات)، مع منع التجزئة لفحص MTU
static double ICMPPing(const char *ip, int payload) {
    int s = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
    if (s < 0) return -1;
    int one = 1; struct timeval tv = {1, 0};
    setsockopt(s, IPPROTO_IP, IP_DONTFRAG, &one, sizeof(one));
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    inet_pton(AF_INET, ip, &a.sin_addr);
    uint8_t p[1500] = {0}, r[2048];
    static uint16_t seq = 0; uint16_t n = ++seq;
    p[0] = 8; p[6] = n >> 8; p[7] = n & 0xff;
    int len = 8 + payload; uint32_t sum = 0;
    for (int i = 0; i < len; i += 2) sum += (p[i] << 8) | p[i + 1];
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    uint16_t ck = ~sum; p[2] = ck >> 8; p[3] = ck & 0xff;
    double t = Now(), ms = -1;
    if (sendto(s, p, len, 0, (struct sockaddr *)&a, sizeof(a)) == len) {
        ssize_t got;
        while (Now() - t < 1000 && (got = recv(s, r, sizeof(r), 0)) > 0) {
            int h = (r[0] & 0x0f) * 4;
            if (got >= h + 8 && r[h] == 0 && r[h + 6] == p[6] && r[h + 7] == p[7]) { ms = Now() - t; break; }
        }
    }
    close(s);
    return ms;
}

static NSString *FindMTU(void) {
    int lo = 1200, hi = 1472, best = -1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        if (ICMPPing("1.1.1.1", mid) >= 0 || ICMPPing("1.1.1.1", mid) >= 0) { best = mid; lo = mid + 1; }
        else hi = mid - 1;
    }
    return best < 0 ? @"تعذر الفحص (قد يكون ICMP محجوباً)" : [NSString stringWithFormat:@"أفضل MTU للمسار: %d", best + 28];
}

static NSString *Gateway(void) {
    struct ifaddrs *list = NULL;
    NSString *out = @"يلزم الاتصال بالواي فاي";
    if (getifaddrs(&list) != 0) return out;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || strcmp(i->ifa_name, "en0")) continue;
        uint32_t ip = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
        uint32_t mask = ntohl(((struct sockaddr_in *)i->ifa_netmask)->sin_addr.s_addr);
        struct in_addr g = { htonl((ip & mask) + 1) };
        char buf[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &g, buf, sizeof(buf));
        double ms = ICMPPing(buf, 32);
        out = [NSString stringWithFormat:@"الراوتر المفترض %s: %@", buf, ms < 0 ? @"لا يرد" : [NSString stringWithFormat:@"%.1f ms", ms]];
    }
    freeifaddrs(list);
    return out;
}

static NSString *Fetch(NSString *url) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *out = nil;
    NSURLRequest *q = [NSURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10];
    [[NSURLSession.sharedSession dataTaskWithRequest:q completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (d) out = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return out ?: @"فشل الاتصال";
}

static NSString *AskHost(void) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *host = nil;
    Main(^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"عنوان السيرفر" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.placeholder = @"example.com"; f.keyboardType = UIKeyboardTypeURL; }];
        [a addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { dispatch_semaphore_signal(sem); }]];
        [a addAction:[UIAlertAction actionWithTitle:@"فحص" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            host = a.textFields.firstObject.text; dispatch_semaphore_signal(sem); }]];
        [Top() presentViewController:a animated:YES completion:nil];
    });
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return host.length ? PingSeries(host, 10) : nil;
}

static NSArray *Providers(void) {
    return @[@[@"Cloudflare", @"1.1.1.1", @"https://cloudflare-dns.com/dns-query"],
             @[@"Google", @"8.8.8.8", @"https://dns.google/dns-query"],
             @[@"Quad9", @"9.9.9.9", @"https://dns.quad9.net/dns-query"],
             @[@"OpenDNS", @"208.67.222.222", @"https://doh.opendns.com/dns-query"],
             @[@"AdGuard", @"94.140.14.14", @"https://dns.adguard-dns.com/dns-query"],
             @[@"CF-Security", @"1.1.1.2", @"https://security.cloudflare-dns.com/dns-query"],
             @[@"CF-Family", @"1.1.1.3", @"https://family.cloudflare-dns.com/dns-query"],
             @[@"AdGuard-Family", @"94.140.14.15", @"https://family.adguard-dns.com/dns-query"],
             @[@"Mullvad-AdBlock", @"194.242.2.3", @"https://adblock.dns.mullvad.net/dns-query"],
             @[@"DNS4EU", @"86.54.11.1", @"https://protective.joindns4.eu/dns-query"]];
}

static NSString *BestDNS(void) {
    NSArray *best = nil; double low = 1e9;
    for (NSArray *p in Providers()) {
        double ms = DNSQuery([p[1] UTF8String]);
        if (ms >= 0 && ms < low) { low = ms; best = p; }
    }
    return best ? DNSProfile(best[0], best[2]) : @"لم يرد أي مزود";
}

static NSString *Diagnose(void) {
    double net = TCPPing(@"1.1.1.1"), name = TCPPing(@"apple.com");
    NSMutableString *o = [NSMutableString stringWithFormat:@"%@\n", Gateway()];
    if (net < 0) [o appendString:@"لا يوجد وصول للإنترنت. تحقق من الراوتر أو المزود."];
    else if (name < 0) [o appendString:@"الإنترنت يعمل لكن أسماء المواقع لا تُحل. جرّب تغيير DNS."];
    else if (net > 150) [o appendString:@"الاتصال يعمل لكن التأخير مرتفع."];
    else [o appendString:@"الاتصال سليم."];
    return o;
}

static NSString *HTMLReport(void) {
    NSString *body = [NSString stringWithFormat:@"%@\n\n%@\n\nDownload: %@\n\n%@",
        Diagnose(), PingSeries(@"1.1.1.1", 5), Speed(NO), Interfaces()];
    NSString *html = [NSString stringWithFormat:@"<meta charset='utf-8'><body dir='rtl'><h1>NetToolbox</h1><pre>%@</pre>", body];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"net-report.html"];
    if (![html writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) return @"تعذر إنشاء التقرير";
    Share([NSURL fileURLWithPath:path]);
    return nil;
}

#pragma mark - Wi-Fi + Cellular

// طلب HTTPS عبر واجهة محددة، يرجع جسم الرد عند 206 فقط
static NSData *RangeGet(NSURL *url, nw_interface_type_t type, long long from, long long to, long long *total) {
    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DEFAULT_CONFIGURATION, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_parameters_set_required_interface_type(params, type);
    nw_endpoint_t ep = nw_endpoint_create_host(url.host.UTF8String, url.port ? url.port.stringValue.UTF8String : "443");
    nw_connection_t c = nw_connection_create(ep, params);
    dispatch_queue_t q = dispatch_queue_create("nt.conn", NULL);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableData *raw = [NSMutableData data];
    nw_connection_set_queue(c, q);
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t st, nw_error_t e) {
        if (st == nw_connection_state_failed || st == nw_connection_state_waiting) dispatch_semaphore_signal(sem);
    });
    nw_connection_start(c);

    NSURLComponents *u = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES];
    NSString *path = u.percentEncodedPath.length ? u.percentEncodedPath : @"/";
    if (u.percentEncodedQuery) path = [path stringByAppendingFormat:@"?%@", u.percentEncodedQuery];
    NSData *req = [[NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: %@\r\nRange: bytes=%lld-%lld\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n",
        path, url.host, from, to] dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_data_t out = dispatch_data_create(req.bytes, req.length, q, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(c, out, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t e) {});

    __block void (^read)(void);
    read = ^{
        nw_connection_receive(c, 1, 65536, ^(dispatch_data_t d, nw_content_context_t ctx, bool done, nw_error_t e) {
            if (d) dispatch_data_apply(d, ^bool(dispatch_data_t r, size_t off, const void *buf, size_t n) {
                [raw appendBytes:buf length:n]; return true; });
            if (e || (done && (!ctx || nw_content_context_get_is_final(ctx)))) dispatch_semaphore_signal(sem);
            else if (read) read();
        });
    };
    read();
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    nw_connection_cancel(c);
    __block NSData *all;
    dispatch_sync(q, ^{ read = nil; all = [raw copy]; });

    NSRange sep = [all rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, all.length)];
    if (sep.location == NSNotFound) return nil;
    NSString *head = [[[NSString alloc] initWithData:[all subdataWithRange:NSMakeRange(0, sep.location)] encoding:NSISOLatin1StringEncoding] lowercaseString];
    if (![head hasPrefix:@"http/1.1 206"]) return nil;
    NSRange cr = [head rangeOfString:@"content-range: bytes "];
    if (cr.location == NSNotFound) return nil;
    NSString *rest = [head substringFromIndex:NSMaxRange(cr)];
    NSRange slash = [rest rangeOfString:@"/"];
    if (total && slash.location != NSNotFound) *total = [[rest substringFromIndex:slash.location + 1] longLongValue];
    NSData *body = [all subdataWithRange:NSMakeRange(NSMaxRange(sep), all.length - NSMaxRange(sep))];
    long long want = total ? 1 : to - from + 1;
    return body.length == want ? body : nil;
}

static NSString *Bonded(void) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *text = nil;
    Main(^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"رابط ملف مباشر (https)" message:@"يستهلك من بيانات الهاتف. الحد 100MB" preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.keyboardType = UIKeyboardTypeURL; }];
        [a addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { dispatch_semaphore_signal(sem); }]];
        [a addAction:[UIAlertAction actionWithTitle:@"تحميل" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            text = a.textFields.firstObject.text; dispatch_semaphore_signal(sem); }]];
        [Top() presentViewController:a animated:YES completion:nil];
    });
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!text) return nil;
    NSURL *url = [NSURL URLWithString:text];
    if (![url.scheme isEqualToString:@"https"] || !url.host) return @"الرابط غير صالح";

    nw_interface_type_t types[2] = {nw_interface_type_wifi, nw_interface_type_cellular};
    long long size = 0;
    if (!RangeGet(url, types[0], 0, 0, &size) && !RangeGet(url, types[1], 0, 0, &size))
        return @"السيرفر لا يدعم التحميل على أجزاء، أو الرابط يعيد التوجيه";
    if (size <= 0 || size > 100 * 1048576) return @"حجم الملف غير معروف أو أكبر من 100MB";

    const long long chunk = 1048576;
    NSMutableData *file = [NSMutableData dataWithLength:(NSUInteger)size];
    NSMutableArray<NSNumber *> *todo = [NSMutableArray array];
    for (long long o = 0; o < size; o += chunk) [todo addObject:@(o)];
    NSLock *lock = [NSLock new];
    long long counts[2] = {0, 0}, *got = counts;
    dispatch_group_t g = dispatch_group_create();
    double start = Now();
    for (int i = 0; i < 2; i++) {
        nw_interface_type_t type = types[i];
        dispatch_group_async(g, dispatch_get_global_queue(0, 0), ^{
            int fails = 0;
            while (fails < 3) {   // الواجهة الأسرع تأخذ أجزاء أكثر
                [lock lock];
                NSNumber *next = todo.firstObject;
                if (next) [todo removeObjectAtIndex:0];
                [lock unlock];
                if (!next) break;
                long long o = next.longLongValue, end = MIN(o + chunk, size) - 1;
                NSData *part = RangeGet(url, type, o, end, NULL);
                [lock lock];
                if (part) {
                    [file replaceBytesInRange:NSMakeRange((NSUInteger)o, part.length) withBytes:part.bytes];
                    got[i] += part.length; fails = 0;
                } else { [todo addObject:next]; fails++; }
                [lock unlock];
            }
        });
    }
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    if (counts[0] + counts[1] != size) return @"لم يكتمل التحميل";
    NSString *name = url.lastPathComponent.length > 1 ? url.lastPathComponent : @"download.bin";
    NSString *dest = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    if (![file writeToFile:dest atomically:YES]) return @"تعذر حفظ الملف";
    double mbps = size * 8.0 / ((Now() - start) / 1000.0) / 1e6;
    NSString *summary = [NSString stringWithFormat:@"Wi-Fi: %.1f MB\nالبيانات: %.1f MB\nالسرعة: %.1f Mbps",
        counts[0] / 1048576.0, counts[1] / 1048576.0, mbps];
    Main(^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"اكتمل" message:summary preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"حفظ الملف" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { Share([NSURL fileURLWithPath:dest]); }]];
        [Top() presentViewController:a animated:YES completion:nil];
    });
    return nil;
}

#pragma mark - The six options

static NSArray *Sections(void) {
    NSArray *dnsBench = F(@"مقارنة سرعة DNS", ^{
        NSMutableString *o = [NSMutableString string];
        for (NSArray *d in Providers()) {
            double ms = DNSQuery([d[1] UTF8String]);
            [o appendFormat:@"%@: %@\n", d[0], ms < 0 ? @"فشل" : [NSString stringWithFormat:@"%.0f ms", ms]];
        }
        return (NSString *)o;
    });
    return @[
      @[@"١. صحة الشبكة", @[
          F(@"تشخيص بلغة بسيطة", ^{ return Diagnose(); }),
          F(@"بنق الراوتر", ^{ return Gateway(); }),
          F(@"أفضل MTU", ^{ return FindMTU(); }),
          F(@"IP العام ومعلومات الاتصال", ^{ return Fetch(@"https://www.cloudflare.com/cdn-cgi/trace"); }),
          F(@"البنق والتذبذب والفشل", ^{ return PingSeries(@"1.1.1.1", 10); }),
          F(@"الواجهات وIP وMTU", ^{ return Interfaces(); })]],
      @[@"٢. التأخير", @[
          F(@"مقارنة IPv4 وIPv6", ^{ return [NSString stringWithFormat:@"IPv4:\n%@\n\nIPv6:\n%@", PingSeries(@"1.1.1.1", 5), PingSeries(@"2606:4700:4700::1111", 5)]; }),
          F(@"إبقاء الشاشة مضاءة (تشغيل/إيقاف)", ^{
              __block BOOL on;
              dispatch_sync(dispatch_get_main_queue(), ^{
                  UIApplication *a = UIApplication.sharedApplication;
                  on = a.idleTimerDisabled = !a.idleTimerDisabled;
              });
              return on ? @"مفعل" : @"متوقف"; }),
          F(@"الحرارة وتوفير الطاقة", ^{ return Device(); })]],
      @[@"٣. الألعاب", @[
          F(@"فحص سيرفر من اختيارك", ^{ return AskHost(); }),
          F(@"بنق مناطق السيرفرات", ^{
              NSMutableString *o = [NSMutableString string];
              for (NSArray *r in @[@[@"البحرين", @"me-south-1"], @[@"فرانكفورت", @"eu-central-1"], @[@"مومباي", @"ap-south-1"], @[@"أمريكا", @"us-east-1"]]) {
                  double ms = TCPPing([NSString stringWithFormat:@"dynamodb.%@.amazonaws.com", r[1]]);
                  [o appendFormat:@"%@: %@\n", r[0], ms < 0 ? @"فشل" : [NSString stringWithFormat:@"%.0f ms", ms]];
              }
              return (NSString *)o; }),
          F(@"ذاكرة التطبيق", ^{ return Device(); })]],
      @[@"٤. DNS والسجل", @[dnsBench,
          F(@"قياس وحفظ في السجل", ^{
              NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
              NSString *now = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
              NSString *entry = [NSString stringWithFormat:@"%@\n%@", now, PingSeries(@"1.1.1.1", 5)];
              NSArray *h = [@[entry] arrayByAddingObjectsFromArray:[u arrayForKey:@"NTHistory"] ?: @[]];
              [u setObject:[h subarrayWithRange:NSMakeRange(0, MIN(h.count, 5))] forKey:@"NTHistory"];
              return entry; }),
          F(@"عرض السجل", ^{
              NSArray *h = [NSUserDefaults.standardUserDefaults arrayForKey:@"NTHistory"];
              return h.count ? [h componentsJoinedByString:@"\n\n"] : @"السجل فارغ"; })]],
      @[@"٥. السرعة والتقرير", @[
          F(@"تحميل بدمج Wi-Fi والبيانات", ^{ return Bonded(); }),
          F(@"تقرير HTML", ^{ return HTMLReport(); }),
          F(@"سرعة التحميل (40MB)", ^{ return Speed(NO); }),
          F(@"سرعة الرفع (16MB)", ^{ return Speed(YES); }),
          F(@"اختبار Bufferbloat", ^{ return Bufferbloat(); }),
          F(@"مراقبة الانقطاع", ^{ return Watchdog(); }),
          F(@"مشاركة تقرير", ^{
              Share([NSString stringWithFormat:@"%@\n%@\n%@", PingSeries(@"1.1.1.1", 5), Speed(NO), Interfaces()]);
              return (NSString *)nil; })]],
      @[@"٦. تغيير DNS والصيانة", ({
          NSMutableArray *r = [NSMutableArray arrayWithObject:F(@"اختيار الأسرع تلقائياً", ^{ return BestDNS(); })];
          for (NSArray *p in Providers())
              [r addObject:F([@"ملف " stringByAppendingString:p[0]], ^{ return DNSProfile(p[0], p[2]); })];
          [r addObject:F(@"طريقة الرجوع لـDNS الأصلي", ^{ return @"الإعدادات > عام > VPN وإدارة الجهاز > احذف ملف التعريف."; })];
          [r addObject:F(@"مسح كاش التطبيق", ^{ [NSURLCache.sharedURLCache removeAllCachedResponses]; return @"تم"; })];
          [r addObject:F(@"مسح سجل القياسات", ^{ [NSUserDefaults.standardUserDefaults removeObjectForKey:@"NTHistory"]; return @"تم"; })];
          r; })]];
}

#pragma mark - UI

@interface NTMenu : UITableViewController
@property (nonatomic, copy) NSArray *rows;
@end

@implementation NTMenu
- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return self.rows.count; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = self.rows[p.row][0];
    c.textLabel.textAlignment = NSTextAlignmentRight;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)p {
    [t deselectRowAtIndexPath:p animated:YES];
    NSArray *row = self.rows[p.row];
    if ([row[1] isKindOfClass:NSArray.class]) {
        NTMenu *next = [NTMenu new];
        next.title = row[0]; next.rows = row[1];
        [self.navigationController pushViewController:next animated:YES];
        return;
    }
    NSString *old = self.title;
    self.title = @"جارٍ التنفيذ…";
    t.userInteractionEnabled = NO;
    NTAction action = row[1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *result = action();
        Main(^{
            self.title = old;
            t.userInteractionEnabled = YES;
            if (!result || !self.view.window) return;
            UIAlertController *a = [UIAlertController alertControllerWithTitle:row[0] message:result preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"تم" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:a animated:YES completion:nil];
        });
    });
}
@end

@interface NTButton : UIButton
@end
@implementation NTButton
- (void)open {
    UIViewController *top = Top();
    if ([top isKindOfClass:UINavigationController.class] &&
        [((UINavigationController *)top).viewControllers.firstObject isKindOfClass:NTMenu.class]) return;
    NTMenu *m = [NTMenu new];
    m.title = @"NetToolbox"; m.rows = Sections();
    [top presentViewController:[[UINavigationController alloc] initWithRootViewController:m] animated:YES completion:nil];
}
- (void)drag:(UIPanGestureRecognizer *)g { self.center = [g locationInView:self.superview]; }
@end

// يبقي الزر ظاهراً: يعيده إذا حُذف أو تبدلت النافذة، ويرفعه فوق أي واجهة
static NTButton *ntButton;
static void KeepButton(void) {
    UIWindow *w = Top().view.window;
    if (w) {
        if (!ntButton) {
            NTButton *b = [NTButton buttonWithType:UIButtonTypeCustom];
            b.frame = CGRectMake(20, 120, 52, 52);
            b.backgroundColor = UIColor.systemBlueColor;
            b.layer.cornerRadius = 26;
            [b setTitle:@"NT" forState:UIControlStateNormal];
            [b addTarget:b action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
            [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:b action:@selector(drag:)]];
            ntButton = b;
        }
        if (ntButton.superview != w) [w addSubview:ntButton];
        ntButton.hidden = NO;
        ntButton.alpha = 1;
        ntButton.layer.zPosition = 9999;
        [w bringSubviewToFront:ntButton];
        if (!CGRectContainsPoint(w.bounds, ntButton.center)) ntButton.center = CGPointMake(46, 146);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ KeepButton(); });
}

__attribute__((constructor)) static void NTInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ KeepButton(); });
}

#import "Include/CustomToastView.h"
#import "Include/MediaSelectionViewController.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import "Include/ThetaHelper.h"
#import "Include/AV1Transcoder.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <AssetsLibrary/AssetsLibrary.h>
#import "Include/ThetaDashManifest.h"
#import <os/log.h>

// Helper functions for cleaner code
static void cleanupTemporaryFiles(NSString *videoPath, NSString *audioPath, NSString *outputPath) {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    
    NSArray *paths = @[videoPath, audioPath, outputPath];
    
    for (int i = 0; i < paths.count; i++) {
        NSError *error;
        if ([fileManager removeItemAtPath:paths[i] error:&error]) {
            // do nothing
        }
    }
}

static void theta_removePath(NSString *path) {
    if (!path.length) return;
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

static BOOL theta_moveReplace(NSString *src, NSString *dst) {
    if (!src.length || !dst.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    theta_removePath(dst);
    NSError *err = nil;
    if ([fm moveItemAtPath:src toPath:dst error:&err]) return YES;
    err = nil;
    if ([fm copyItemAtPath:src toPath:dst error:&err]) {
        theta_removePath(src);
        return YES;
    }
    NSLog(@"theta_moveReplace failed %@ -> %@: %@", src, dst, err);
    return NO;
}

static void theta_sweepStaleReelSaveFiles(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    if (docs.length) [roots addObject:docs];
    if (caches.length) [roots addObject:caches];
    [roots addObject:NSTemporaryDirectory()];
    NSArray<NSString *> *staleNames = @[
        @"video.mp4", @"audio.m4a", @"audio.aac", @"audio_lc.m4a",
        @"output.mp4", @"output_h264.mp4"
    ];
    for (NSString *root in roots) {
        for (NSString *name in staleNames) {
            theta_removePath([root stringByAppendingPathComponent:name]);
        }
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *item in items) {
            if ([item hasPrefix:@"theta_save_"] || [item hasPrefix:@"theta-save"] || [item hasPrefix:@"theta_bulk_"]) {
                theta_removePath([root stringByAppendingPathComponent:item]);
            }
        }
    }
}

static NSString *theta_makeReelSaveWorkDir(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"theta-save-%@", [[NSUUID UUID] UUIDString]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static BOOL theta_tryBeginSaveJob(void) {
    __block BOOL began = NO;
    void (^begin)(void) = ^{
        began = [ThetaHelper tryBeginGlobalDownloadOrNotify];
    };
    if ([NSThread isMainThread]) {
        begin();
    } else {
        dispatch_sync(dispatch_get_main_queue(), begin);
    }
    return began;
}

static void showCompletionToast(CustomToastView *progressToast, BOOL success, NSString *title, NSString *subtitle, UIImage *icon, NSURL *url) {
    if (progressToast) {
        [progressToast completeProgressWithTitle:title subtitle:subtitle icon:icon url:url];
        if (success) {
            // Haptic feedback for success
            UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [generator impactOccurred];
        }
    } else {
        [ThetaHelper showToastWithTitle:title subtitle:subtitle icon:icon autoHide:4 openURL:url];
    }
}

static void downloadHDVideoSelectingURL(IGVideo *inputVideo, NSString *selectedVideoURL);

static void downloadHDVideo(IGVideo *inputVideo) {
    downloadHDVideoSelectingURL(inputVideo, nil);
}

static void downloadHDVideoSelectingURL(IGVideo *inputVideo, NSString *selectedVideoURL) {
    NSData *videoData = ThetaValueForKey(inputVideo, @"dashManifestData");
    os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: downloadHDVideo video=%{public}s manifest=%lu url=%d",
           inputVideo ? class_getName([inputVideo class]) : "nil",
           [videoData isKindOfClass:[NSData class]] ? (unsigned long)videoData.length : 0UL, selectedVideoURL != nil);
    if (![videoData isKindOfClass:[NSData class]] || videoData.length == 0) {
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: no dashManifestData, giving up");
        return;
    }
    if (!theta_tryBeginSaveJob()) {
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: another save job is running, ignored");
        return;
    }
    
    // Show initial progress toast
    CustomToastView *progressToast = [CustomToastView showProgressToastWithTitle:@"Saving video" subtitle:@"Preparing..."];
    
    // Run everything on a background queue to avoid blocking UI
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSString *videoManifest = [[NSString alloc] initWithData:videoData encoding:NSUTF8StringEncoding];
        NSString *videoURLString = selectedVideoURL.length > 0 ? selectedVideoURL : IGDashManifestBestCompatibleURL(videoManifest);
        NSString *audioURLString = IGDashManifestBestAudioURL(videoManifest);
        
        if (!videoURLString.length || ![NSURL URLWithString:videoURLString]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                showCompletionToast(progressToast, NO, @"Error", @"Could not parse video URLs from manifest", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
            });
            [ThetaHelper endGlobalDownload];
            return;
        }
        
        // Check if audio is available (ensure URL is valid)
        NSURL *audioTestURL = audioURLString.length > 0 ? [NSURL URLWithString:audioURLString] : nil;
        __block BOOL hasAudio = (audioURLString != nil && audioURLString.length > 0 && audioTestURL != nil);

        NSString *documentsPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        theta_sweepStaleReelSaveFiles();
        NSString *workDir = theta_makeReelSaveWorkDir();
        __block BOOL jobFinished = NO;
        void (^finishJob)(void) = ^{
            if (jobFinished) return;
            jobFinished = YES;
            theta_removePath(workDir);
            [ThetaHelper endGlobalDownload];
        };
        NSString *videoPath = [workDir stringByAppendingPathComponent:@"video.mp4"];
        __block NSString *audioPath = [workDir stringByAppendingPathComponent:@"audio.m4a"];
        NSFileManager *fm = [NSFileManager defaultManager];

    // Create dispatch group to wait for downloads
    dispatch_group_t downloadGroup = dispatch_group_create();
    
    // download video and audio to their respective paths
    NSURLSession *session = [NSURLSession sharedSession];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [progressToast updateProgressWithTitle:@"Downloading video" subtitle:@"Fetching video stream..."];
    });
    
    dispatch_group_enter(downloadGroup);
    NSURLSessionDownloadTask *videoTask = [session downloadTaskWithURL:[NSURL URLWithString:videoURLString] completionHandler:^(NSURL * _Nullable location, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (error) {
            NSLog(@"Error downloading video: %@", error);
            dispatch_async(dispatch_get_main_queue(), ^{
                [progressToast completeProgressWithTitle:@"Error" subtitle:@"Failed to download video" icon:nil url:nil];
            });
        } else if (location) {
            theta_moveReplace(location.path, videoPath);
        }
        dispatch_group_leave(downloadGroup);
    }];
    [videoTask resume];
    
    if (hasAudio) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [progressToast updateProgressWithTitle:@"Downloading audio" subtitle:@"Fetching audio stream..."];
        });
        
        dispatch_group_enter(downloadGroup);
        NSURLSessionDownloadTask *audioTask = [session downloadTaskWithURL:[NSURL URLWithString:audioURLString] completionHandler:^(NSURL * _Nullable location, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            if (error) {
                NSLog(@"Error downloading audio: %@", error);
            } else if (location) {
                theta_moveReplace(location.path, audioPath);
            }
            dispatch_group_leave(downloadGroup);
        }];
        [audioTask resume];
    }

    // Wait for both tasks to complete
    dispatch_group_wait(downloadGroup, DISPATCH_TIME_FOREVER);
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [progressToast updateProgressWithTitle:@"Processing video" subtitle:@"Merging audio and video..."];
    });

    // verify both files exist and are non-empty
        NSDictionary *downloadedVideoAttrs = [fm attributesOfItemAtPath:videoPath error:nil];
        if (![fm fileExistsAtPath:videoPath] || !downloadedVideoAttrs || [downloadedVideoAttrs fileSize] == 0) {
            NSLog(@"Video file missing or empty: %@", videoPath);
            dispatch_async(dispatch_get_main_queue(), ^{
                showCompletionToast(progressToast, NO, @"Error", @"Failed to download video", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
            });
            finishJob();
            return;
        }
        if (hasAudio) {
            NSString *preparedAudio = ThetaPrepareDashAudioForMerge(audioPath);
            if (preparedAudio.length) {
                audioPath = preparedAudio;
            } else {
                NSLog(@"Audio file missing, empty, or undecodable; continuing with video only: %@", audioPath);
                hasAudio = NO;
            }
        }
        
        // Detect and log video encoding
        AVAsset *videoAsset = [AVAsset assetWithURL:[NSURL fileURLWithPath:videoPath]];
        {
            dispatch_semaphore_t videoKeysSem = dispatch_semaphore_create(0);
            [videoAsset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"] completionHandler:^{
                dispatch_semaphore_signal(videoKeysSem);
            }];
            dispatch_semaphore_wait(videoKeysSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
        }
        NSArray<AVAssetTrack *> *videoTracks = [videoAsset tracksWithMediaType:AVMediaTypeVideo];
        BOOL needsFFmpegTranscode = NO;
        if (videoTracks.count > 0) {
            AVAssetTrack *videoTrack = videoTracks[0];
            NSArray *formatDescriptions = [videoTrack formatDescriptions];
            if (formatDescriptions.count > 0) {
                CMFormatDescriptionRef formatDesc = (__bridge CMFormatDescriptionRef)formatDescriptions[0];
                FourCharCode codec = CMFormatDescriptionGetMediaSubType(formatDesc);
                NSString *codecString = [NSString stringWithFormat:@"%c%c%c%c", 
                                        (char)(codec >> 24), 
                                        (char)(codec >> 16), 
                                        (char)(codec >> 8), 
                                        (char)codec];
                
                // AV1 *and* VP8/VP9 are unexportable by every AVAssetExportSession preset, so
                // skip the AVAsset merge and use FFmpeg directly. IG serves story video as VP9,
                // which is what made all nine presets fail with -11838 in under a millisecond.
                needsFFmpegTranscode = ThetaCodecRequiresFFmpegTranscode(codec);
                os_log(OS_LOG_DEFAULT, "[Theta] SaveVideo: source codec=%{public}s ffmpeg=%d",
                       codecString.UTF8String ?: "????", needsFFmpegTranscode);
            }
        }
        
        // If AVFoundation can't export this codec, go directly to FFmpeg transcoding
        if (needsFFmpegTranscode) {
            
            NSString *h264OutputPath = [workDir stringByAppendingPathComponent:@"output_h264.mp4"];
            
            // Remove if exists
            if ([fm fileExistsAtPath:h264OutputPath]) {
                [fm removeItemAtPath:h264OutputPath error:nil];
            }
            
            // Transcode using FFmpeg - pass original video file (not merged)
            NSError *transcodeError = nil;
            BOOL success = [AV1Transcoder transcodeAV1ToH264:videoPath 
                                                   outputPath:h264OutputPath 
                                                    audioPath:hasAudio ? audioPath : nil
                                                        error:&transcodeError 
                                                progressBlock:^(NSString *status, float progress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Downloading video..."
                                                  subtitle:@""
                                                  progress:progress];
                });
            }];

            NSString *fileToSave = h264OutputPath;
            if (!success) {
                NSLog(@"FFmpeg transcoding failed (%@); trying native export", transcodeError);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Converting video..."];
                });
                BOOL nativeOK = ThetaExportPhotosCompatibleMP4(videoPath, audioPath, hasAudio, h264OutputPath);
                if (nativeOK) {
                    success = YES;
                    fileToSave = h264OutputPath;
                } else {
                    NSLog(@"Native export failed; Photos may still reject original AV1");
                    fileToSave = videoPath;
                }
            }
            
            // Save the transcoded file
            dispatch_async(dispatch_get_main_queue(), ^{
                [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Preparing to save..."];
            });
            
            // Check save method preference
            NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
            
            if (saveMethod == 0) {
                // Save to camera roll
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Adding to camera roll..."];
                });
                NSDictionary *fileAttrs = [fm attributesOfItemAtPath:fileToSave error:nil];
                if (!fileAttrs || [fileAttrs fileSize] == 0) {
                    NSLog(@"Video file is empty");
                    dispatch_async(dispatch_get_main_queue(), ^{
                        showCompletionToast(progressToast, NO, @"Error", @"Video file is invalid", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                    });
                    finishJob();
                } else {
                    ThetaPhotoLibraryImportVideoFromURL([NSURL fileURLWithPath:fileToSave], ^(BOOL ok, NSError *error) {
                        if (ok) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                NSString *finalTitle = (saveMethod == 0) ? @"Saved to camera roll!" : @"Saved to local folder!";
                                NSString *finalSubtitle = (saveMethod == 0) ? @"Tap here to go to camera roll." : @"";
                                NSURL *finalURL = (saveMethod == 0) ? [NSURL URLWithString:@"photos-redirect://"] : nil;
                                showCompletionToast(progressToast, YES, finalTitle, finalSubtitle, [UIImage systemImageNamed:@"checkmark.circle.fill"], finalURL);
                            });
                        } else {
                            NSLog(@"Failed to save video: %@", error);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                showCompletionToast(progressToast, NO, @"Error", @"Photos couldn't import this video", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                            });
                        }
                        finishJob();
                    });
                }
            } else {
                // Save to AudioNotes folder
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Moving to AudioNotes folder..."];
                });
                
                NSString *audioNotesDir = [documentsPath stringByAppendingPathComponent:@"AudioNotes"];
                if (![fm fileExistsAtPath:audioNotesDir]) {
                    [fm createDirectoryAtPath:audioNotesDir withIntermediateDirectories:YES attributes:nil error:nil];
                }
                
                NSDateFormatter *formatter = [NSDateFormatter new];
                [formatter setDateFormat:@"yyyyMMdd-HHmmss"];
                NSString *destName = [NSString stringWithFormat:@"Video-%@.mp4", [formatter stringFromDate:[NSDate date]]];
                NSString *destPath = [audioNotesDir stringByAppendingPathComponent:destName];
                
                NSError *moveError = nil;
                if ([fm moveItemAtPath:fileToSave toPath:destPath error:&moveError]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                        NSString *finalTitle = (saveMethod == 0) ? @"Saved to camera roll!" : @"Saved to local folder!";
                        NSString *finalSubtitle = (saveMethod == 0) ? @"Tap here to go to camera roll." : @"Saved to AudioNotes folder.";
                        NSURL *finalURL = (saveMethod == 0) ? [NSURL URLWithString:@"photos-redirect://"] : nil;
                        showCompletionToast(progressToast, YES, finalTitle, finalSubtitle, [UIImage systemImageNamed:@"checkmark.circle.fill"], finalURL);
                    });
                } else {
                    NSLog(@"Error moving video to AudioNotes: %@", moveError);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        showCompletionToast(progressToast, NO, @"Error", @"Could not move video", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                    });
                }
                finishJob();
            }
            
            // Exit early - don't continue with AVAsset merge path
            return;
        }
        
        // Detect and log audio encoding if audio file exists
        if (hasAudio) {
            AVAsset *audioAsset = [AVAsset assetWithURL:[NSURL fileURLWithPath:audioPath]];
            NSArray<AVAssetTrack *> *audioTracks = [audioAsset tracksWithMediaType:AVMediaTypeAudio];
            if (audioTracks.count > 0) {
                AVAssetTrack *audioTrack = audioTracks[0];
                NSArray *formatDescriptions = [audioTrack formatDescriptions];
                if (formatDescriptions.count > 0) {
                    CMFormatDescriptionRef formatDesc = (__bridge CMFormatDescriptionRef)formatDescriptions[0];
                    FourCharCode codec = CMFormatDescriptionGetMediaSubType(formatDesc);
                    NSString *codecString = [NSString stringWithFormat:@"%c%c%c%c", 
                                            (char)(codec >> 24), 
                                            (char)(codec >> 16), 
                                            (char)(codec >> 8), 
                                            (char)codec];
                }
            }
        }
        
        // Merge and export to a camera-roll-friendly MP4 (interleaved, AAC, moov placement suited for Photos)
        __block NSString *outputPath = [workDir stringByAppendingPathComponent:@"output.mp4"];
        __block NSURL *outputURL = [NSURL fileURLWithPath:outputPath];
        
        // Remove output file if it exists
        if ([fm fileExistsAtPath:outputPath]) {
            [fm removeItemAtPath:outputPath error:nil];
        }
        
        // Create composition
        AVMutableComposition *composition = [AVMutableComposition composition];
        AVMutableCompositionTrack *compositionVideoTrack = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
        AVMutableCompositionTrack *compositionAudioTrack = nil;
        
        AVAsset *videoAssetForMerge = [AVAsset assetWithURL:[NSURL fileURLWithPath:videoPath]];
        {
            dispatch_semaphore_t loadSem = dispatch_semaphore_create(0);
            [videoAssetForMerge loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"] completionHandler:^{
                dispatch_semaphore_signal(loadSem);
            }];
            dispatch_semaphore_wait(loadSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
        }
        AVAssetTrack *videoTrackForMerge = [[videoAssetForMerge tracksWithMediaType:AVMediaTypeVideo] firstObject];
        AVAsset *audioAssetForMerge = nil;
        AVAssetTrack *audioTrackForMerge = nil;
        if (hasAudio) {
            audioAssetForMerge = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:audioPath] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
            dispatch_semaphore_t audioSem = dispatch_semaphore_create(0);
            [audioAssetForMerge loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"] completionHandler:^{
                dispatch_semaphore_signal(audioSem);
            }];
            dispatch_semaphore_wait(audioSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
            audioTrackForMerge = [[audioAssetForMerge tracksWithMediaType:AVMediaTypeAudio] firstObject];
        }
        
        CMTime videoDur = videoAssetForMerge.duration;
        CMTime mergeDur = videoDur;
        if (audioTrackForMerge && audioAssetForMerge && CMTIME_IS_NUMERIC(audioAssetForMerge.duration)) {
            mergeDur = CMTimeMinimum(videoDur, audioAssetForMerge.duration);
        }
        if (!CMTIME_IS_NUMERIC(mergeDur) || CMTIME_COMPARE_INLINE(mergeDur, <=, kCMTimeZero)) {
            mergeDur = videoDur;
        }
        
        NSError *videoInsertError = nil;
        CMTimeRange mergeRange = CMTimeRangeMake(kCMTimeZero, mergeDur);
        if (videoTrackForMerge) {
            [compositionVideoTrack insertTimeRange:mergeRange ofTrack:videoTrackForMerge atTime:kCMTimeZero error:&videoInsertError];
            if (videoInsertError) {
                NSLog(@"Error adding video track: %@", videoInsertError);
                dispatch_async(dispatch_get_main_queue(), ^{
                    showCompletionToast(progressToast, NO, @"Error", @"Could not process video track", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                });
                finishJob();
                return;
            }
        }
        
        if (hasAudio && audioTrackForMerge) {
            compositionAudioTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            NSError *audioInsertError = nil;
            [compositionAudioTrack insertTimeRange:mergeRange ofTrack:audioTrackForMerge atTime:kCMTimeZero error:&audioInsertError];
            if (audioInsertError) {
                NSLog(@"Error adding audio track: %@", audioInsertError);
                dispatch_async(dispatch_get_main_queue(), ^{
                    showCompletionToast(progressToast, NO, @"Error", @"Could not merge audio", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                });
                finishJob();
                return;
            }
        } else if (hasAudio) {
            NSLog(@"Warning: No decodable audio track in downloaded audio file");
        }
        
        AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetHighestQuality];
        exportSession.outputURL = outputURL;
        exportSession.outputFileType = AVFileTypeMPEG4;
        if ([exportSession respondsToSelector:@selector(setShouldOptimizeForNetworkUse:)]) {
            exportSession.shouldOptimizeForNetworkUse = YES;
        }
        
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        
        [exportSession exportAsynchronouslyWithCompletionHandler:^{
            if (exportSession.status == AVAssetExportSessionStatusCompleted) {
                // Verify the merged output actually contains audio
                AVAsset *mergedAsset = [AVAsset assetWithURL:outputURL];
                NSArray<AVAssetTrack *> *mergedAudioTracks = [mergedAsset tracksWithMediaType:AVMediaTypeAudio];
                if (hasAudio && mergedAudioTracks.count <= 0) {
                    NSLog(@"ThetaSave: export completed without an audio track (DASH audio may be unsupported)");
                }
                
                // Check and request photo library authorization
                PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
                
                if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
                    // Verify file exists and get file info
                    NSError *fileError = nil;
                    NSDictionary *fileAttrs = [fm attributesOfItemAtPath:outputPath error:&fileError];
                    if (fileError) {
                        NSLog(@"Error reading output file attributes: %@", fileError);
                    }
                    
                    BOOL fileExists = [fm fileExistsAtPath:outputPath];
                    
                    // Check if file is compatible with Photos library
                    // AV1 video may not be supported by Photos, need to re-encode to H.264
                    AVAsset *checkAsset = [AVAsset assetWithURL:outputURL];
                    NSArray<AVAssetTrack *> *checkVideoTracks = [checkAsset tracksWithMediaType:AVMediaTypeVideo];
                    if (checkVideoTracks.count > 0) {
                        AVAssetTrack *checkVideoTrack = checkVideoTracks[0];
                        NSArray *checkFormatDescriptions = [checkVideoTrack formatDescriptions];
                        if (checkFormatDescriptions.count > 0) {
                            CMFormatDescriptionRef formatDesc = (__bridge CMFormatDescriptionRef)checkFormatDescriptions[0];
                            FourCharCode codec = CMFormatDescriptionGetMediaSubType(formatDesc);
                            
                            // Codecs no export preset can write (AV1, VP8/VP9)
                            if (ThetaCodecRequiresFFmpegTranscode(codec)) {
                                NSString *h264OutputPath = [workDir stringByAppendingPathComponent:@"output_h264.mp4"];
                                
                                // Remove if exists
                                if ([fm fileExistsAtPath:h264OutputPath]) {
                                    [fm removeItemAtPath:h264OutputPath error:nil];
                                }
                                
                            // Transcode using our AV1Transcoder (uses dlopen for ffmpeg)
                            // Pass separate audio file if available (AVAsset can't read xHE-AAC from DASH)
                            NSError *transcodeError = nil;
                            BOOL success = [AV1Transcoder transcodeAV1ToH264:outputPath 
                                                                   outputPath:h264OutputPath 
                                                                    audioPath:hasAudio ? audioPath : nil
                                                                        error:&transcodeError 
                                                                progressBlock:^(NSString *status, float progress) {
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    [progressToast updateProgressWithTitle:@"Downloading video..."
                                                                  subtitle:@""
                                                                  progress:progress];
                                });
                            }];
                            
                            if (success) {
                                // Warn user if audio was expected but not present
                                if (hasAudio) {
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        [progressToast updateProgressWithTitle:@"Note" subtitle:@"Video saved, but audio from DASH may be incompatible"];
                                    });
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                        [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Preparing to save..."];
                                    });
                                }
                                
                                // Check save method preference
                                NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                
                                if (saveMethod == 0) {
                                    // Save to camera roll
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Adding to camera roll..."];
                                    });
                                    
                                    #ifdef SIDELOAD
                                        // For sideload builds, must load video into memory (file URLs don't work in sandbox)
                                        // Verify file exists and has content
                                        NSDictionary *fileAttrs = [fm attributesOfItemAtPath:h264OutputPath error:nil];
                                        unsigned long long fileSize = [fileAttrs fileSize];
                                        
                                        if (fileSize == 0 || !fileAttrs) {
                                            NSLog(@"Transcoded file is empty or doesn't exist");
                                            dispatch_async(dispatch_get_main_queue(), ^{
                                                showCompletionToast(progressToast, NO, @"Error", @"Transcoded video file is invalid", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                                            });
                                                                    finishJob();
                dispatch_semaphore_signal(semaphore);
                                        } else {
                                            // Load video data into memory (required for sandboxed apps)
                                            // Copy video to app's Library/Caches which is more accessible
                                            NSString *cacheVideoPath = [workDir stringByAppendingPathComponent:@"import.mp4"];
                                            
                                            NSError *copyError = nil;
                                            if ([fm copyItemAtPath:h264OutputPath toPath:cacheVideoPath error:&copyError]) {
                                                
                                                // Use legacy ALAssetsLibrary with file URL from Caches
                                                #pragma clang diagnostic push
                                                #pragma clang diagnostic ignored "-Wdeprecated-declarations"
                                                ALAssetsLibrary *library = [[ALAssetsLibrary alloc] init];
                                                [library writeVideoAtPathToSavedPhotosAlbum:[NSURL fileURLWithPath:cacheVideoPath] completionBlock:^(NSURL *assetURL, NSError *error) {
                                                    if (assetURL && !error) {
                                                        
                                                        dispatch_async(dispatch_get_main_queue(), ^{
                                                            NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                                            NSString *finalTitle = (saveMethod == 0) ? @"Saved to camera roll!" : @"Saved to local folder!";
                                                            NSString *finalSubtitle = (saveMethod == 0) ? @"Tap here to go to camera roll." : @"";
                                                            NSURL *finalURL = (saveMethod == 0) ? [NSURL URLWithString:@"photos-redirect://"] : nil;
                                                            showCompletionToast(progressToast, YES, finalTitle, finalSubtitle, [UIImage systemImageNamed:@"checkmark.circle.fill"], finalURL);
                                                        });
                                                        
                                                        // Clean up all temporary files
                                                        [fm removeItemAtPath:videoPath error:nil];
                                                        if (hasAudio) {
                                                            [fm removeItemAtPath:audioPath error:nil];
                                                        }
                                                        [fm removeItemAtPath:outputPath error:nil];
                                                        [fm removeItemAtPath:h264OutputPath error:nil];
                                                        [fm removeItemAtPath:cacheVideoPath error:nil];
                                                    } else {
                                                        NSLog(@"Failed to save video using ALAssetsLibrary: %@", error);
                                                        NSLog(@"Error domain: %@, code: %ld", error.domain, (long)error.code);
                                                        dispatch_async(dispatch_get_main_queue(), ^{
                                                            NSString *errorMsg = error.localizedDescription ?: @"Unknown error";
                                                            showCompletionToast(progressToast, NO, @"Error", [NSString stringWithFormat:@"Save failed: %@", errorMsg], [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                                                        });
                                                        // Don't clean up so user can debug
                                                    }
                                                                            finishJob();
                dispatch_semaphore_signal(semaphore);
                                                }];
                                                #pragma clang diagnostic pop
                                            } else {
                                                NSLog(@"Failed to copy video to Caches: %@", copyError);
                                                dispatch_async(dispatch_get_main_queue(), ^{
                                                    showCompletionToast(progressToast, NO, @"Error", @"Failed to prepare video", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                                                });
                                                                        finishJob();
                dispatch_semaphore_signal(semaphore);
                                            }
                                        }
                                    #else
                                        // For jailbreak builds, use file URL (faster, no memory copy)
                                        NSURL *h264OutputURL = [NSURL fileURLWithPath:h264OutputPath];
                                        ThetaPhotoLibraryImportVideoFromURL(h264OutputURL, ^(BOOL success, NSError * _Nullable error) {
                                            if (success) {
                                                
                                                dispatch_async(dispatch_get_main_queue(), ^{
                                                    NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                                    NSString *finalTitle = (saveMethod == 0) ? @"Saved to camera roll!" : @"Saved to local folder!";
                                                    NSString *finalSubtitle = (saveMethod == 0) ? @"Tap here to go to camera roll." : @"";
                                                    NSURL *finalURL = (saveMethod == 0) ? [NSURL URLWithString:@"photos-redirect://"] : nil;
                                                    showCompletionToast(progressToast, YES, finalTitle, finalSubtitle, [UIImage systemImageNamed:@"checkmark.circle.fill"], finalURL);
                                                });
                                                
                                                // Clean up all temporary files
                                                [fm removeItemAtPath:videoPath error:nil];
                                                if (hasAudio) {
                                                    [fm removeItemAtPath:audioPath error:nil];
                                                }
                                                [fm removeItemAtPath:outputPath error:nil];
                                                [fm removeItemAtPath:h264OutputPath error:nil];
                                            } else {
                                                NSLog(@"Failed to save H.264 video to camera roll: %@", error);
                                                dispatch_async(dispatch_get_main_queue(), ^{
                                                    showCompletionToast(progressToast, NO, @"Error", @"Failed to save to camera roll", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                                                });
                                            }
                                                                    finishJob();
                dispatch_semaphore_signal(semaphore);
                                        });
                                    #endif
                                } else {
                                    // Save to AudioNotes folder
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Moving to AudioNotes folder..."];
                                    });
                                    
                                    NSString *audioNotesDir = [documentsPath stringByAppendingPathComponent:@"AudioNotes"];
                                    if (![fm fileExistsAtPath:audioNotesDir]) {
                                        [fm createDirectoryAtPath:audioNotesDir withIntermediateDirectories:YES attributes:nil error:nil];
                                    }
                                    
                                    NSDateFormatter *formatter = [NSDateFormatter new];
                                    [formatter setDateFormat:@"yyyyMMdd-HHmmss"];
                                    NSString *destName = [NSString stringWithFormat:@"Video-%@.mp4", [formatter stringFromDate:[NSDate date]]];
                                    NSString *destPath = [audioNotesDir stringByAppendingPathComponent:destName];
                                    
                                    NSError *moveError = nil;
                                    if ([fm moveItemAtPath:h264OutputPath toPath:destPath error:&moveError]) {
                                        
                                        dispatch_async(dispatch_get_main_queue(), ^{
                                            NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                            NSString *finalTitle = (saveMethod == 0) ? @"Saved to camera roll!" : @"Saved to local folder!";
                                            NSString *finalSubtitle = (saveMethod == 0) ? @"Tap here to go to camera roll." : @"Saved to local folder.";
                                            NSURL *finalURL = (saveMethod == 0) ? [NSURL URLWithString:@"photos-redirect://"] : nil;
                                            showCompletionToast(progressToast, YES, finalTitle, finalSubtitle, [UIImage systemImageNamed:@"checkmark.circle.fill"], finalURL);
                                        });
                                        
                                        // Clean up all temporary files except the final one
                                        [fm removeItemAtPath:videoPath error:nil];
                                        if (hasAudio) {
                                            [fm removeItemAtPath:audioPath error:nil];
                                        }
                                        [fm removeItemAtPath:outputPath error:nil];
                                        // Don't remove h264OutputPath - we moved it to AudioNotes
                                    } else {
                                        NSLog(@"Error moving video to AudioNotes: %@", moveError);
                                        dispatch_async(dispatch_get_main_queue(), ^{
                                            showCompletionToast(progressToast, NO, @"Error", @"Could not move video to AudioNotes.", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                                        });
                                    }
                                                            finishJob();
                dispatch_semaphore_signal(semaphore);
                                }
                                } else {
                                    NSLog(@"Transcoding failed (%@); trying native export", transcodeError);
                                    dispatch_async(dispatch_get_main_queue(), ^{
                                        [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Converting video..."];
                                    });
                                    if (ThetaExportPhotosCompatibleMP4(outputPath, audioPath, hasAudio, h264OutputPath)) {
                                        outputPath = h264OutputPath;
                                        outputURL = [NSURL fileURLWithPath:h264OutputPath];
                                    }
                                }
                                if (success) return;
                            }
                        }
                    }
                    
                // Try to save directly if not AV1
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Adding to camera roll..."];
                });
                
                ThetaPhotoLibraryImportVideoFromURL(outputURL, ^(BOOL success, NSError * _Nullable error) {
                    if (success) {
                        
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [progressToast completeProgressWithTitle:@"Success!" subtitle:@"Video saved to camera roll" icon:nil url:nil];
                        });
                        
                        // Clean up temporary files after saving to camera roll
                        [fm removeItemAtPath:videoPath error:nil];
                        if (hasAudio) {
                            [fm removeItemAtPath:audioPath error:nil];
                        }
                        [fm removeItemAtPath:outputPath error:nil];
                    } else {
                        NSLog(@"Failed to save video to camera roll: %@", error);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [progressToast completeProgressWithTitle:@"Error" subtitle:@"Failed to save to camera roll" icon:nil url:nil];
                        });
                    }
                                            finishJob();
                dispatch_semaphore_signal(semaphore);
                });
                } else if (status == PHAuthorizationStatusNotDetermined) {
                    // Request authorization
                    [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus newStatus) {
                        NSLog(@"Photo library authorization status after request: %ld", (long)newStatus);
                        if (newStatus == PHAuthorizationStatusAuthorized || newStatus == PHAuthorizationStatusLimited) {
                            ThetaPhotoLibraryImportVideoFromURL(outputURL, ^(BOOL success, NSError * _Nullable error) {
                                if (success) {
                                    
                                    // Clean up temporary files after saving to camera roll
                                    [fm removeItemAtPath:videoPath error:nil];
                                    if (hasAudio) {
                                        [fm removeItemAtPath:audioPath error:nil];
                                    }
                                    [fm removeItemAtPath:outputPath error:nil];
                                } else {
                                    NSLog(@"Failed to save video to camera roll: %@", error);
                                }
                                                        finishJob();
                dispatch_semaphore_signal(semaphore);
                            });
                        } else {
                            NSLog(@"Photo library access denied by user");
                                                    finishJob();
                dispatch_semaphore_signal(semaphore);
                        }
                    }];
                } else {
                    NSLog(@"Photo library access denied or restricted. Status: %ld", (long)status);
                                            finishJob();
                dispatch_semaphore_signal(semaphore);
                }
            } else {
                // %{public}s — os_log redacts %@, and the export error is the whole diagnosis here.
                NSError *exportError = exportSession.error;
                os_log(OS_LOG_DEFAULT,
                       "[Theta] SaveVideo: export failed status=%ld domain=%{public}s code=%ld reason=%{public}s hasAudio=%d",
                       (long)exportSession.status,
                       exportError.domain.UTF8String ?: "(none)",
                       (long)exportError.code,
                       exportError.localizedDescription.UTF8String ?: "(none)",
                       hasAudio);

                // Recovery runs on our own queue, never inside this completion handler: it starts
                // further export sessions and blocks on them, and nesting that inside AVFoundation's
                // callback is not something the framework promises to survive.
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                NSString *fallbackPath = [workDir stringByAppendingPathComponent:@"output_fallback.mp4"];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [progressToast updateProgressWithTitle:@"Saving video" subtitle:@"Converting video..."];
                });
                BOOL fallbackOK = ThetaExportPhotosCompatibleMP4(videoPath, audioPath, hasAudio, fallbackPath);
                os_log(OS_LOG_DEFAULT, "[Theta] SaveVideo: compatible-preset fallback %{public}s",
                       fallbackOK ? "succeeded" : "failed");

                // Every AVFoundation preset refusing the source means the codec is one the export
                // pipeline cannot read at all (AV1 is the usual case). FFmpeg can, so try it before
                // reporting failure — the same transcoder the detected-AV1 path uses.
                if (!fallbackOK) {
                    NSError *transcodeError = nil;
                    fallbackOK = [AV1Transcoder transcodeAV1ToH264:videoPath
                                                        outputPath:fallbackPath
                                                         audioPath:hasAudio ? audioPath : nil
                                                             error:&transcodeError
                                                     progressBlock:^(NSString *status, float progress) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [progressToast updateProgressWithTitle:@"Converting video" subtitle:@"" progress:progress];
                        });
                    }];
                    os_log(OS_LOG_DEFAULT, "[Theta] SaveVideo: ffmpeg transcode fallback %{public}s reason=%{public}s",
                           fallbackOK ? "succeeded" : "failed",
                           transcodeError.localizedDescription.UTF8String ?: "(none)");
                }

                if (!fallbackOK) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        showCompletionToast(progressToast, NO, @"Error", @"Could not prepare video for saving", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                    });
                    finishJob();
                    dispatch_semaphore_signal(semaphore);
                    return;
                }

                NSInteger fallbackSaveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                if (fallbackSaveMethod != 0) {
                    NSString *audioNotesDir = [documentsPath stringByAppendingPathComponent:@"AudioNotes"];
                    if (![fm fileExistsAtPath:audioNotesDir]) {
                        [fm createDirectoryAtPath:audioNotesDir withIntermediateDirectories:YES attributes:nil error:nil];
                    }
                    NSDateFormatter *formatter = [NSDateFormatter new];
                    [formatter setDateFormat:@"yyyyMMdd-HHmmss"];
                    NSString *destPath = [audioNotesDir stringByAppendingPathComponent:
                                          [NSString stringWithFormat:@"Video-%@.mp4", [formatter stringFromDate:[NSDate date]]]];
                    NSError *moveError = nil;
                    BOOL moved = [fm moveItemAtPath:fallbackPath toPath:destPath error:&moveError];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (moved) {
                            showCompletionToast(progressToast, YES, @"Saved to local folder!", @"Saved to local folder.", [UIImage systemImageNamed:@"checkmark.circle.fill"], nil);
                        } else {
                            showCompletionToast(progressToast, NO, @"Error", @"Could not move video to AudioNotes.", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                        }
                    });
                    [fm removeItemAtPath:videoPath error:nil];
                    if (hasAudio) [fm removeItemAtPath:audioPath error:nil];
                    finishJob();
                    dispatch_semaphore_signal(semaphore);
                    return;
                }

                ThetaPhotoLibraryImportVideoFromURL([NSURL fileURLWithPath:fallbackPath], ^(BOOL success, NSError * _Nullable error) {
                    if (success) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            showCompletionToast(progressToast, YES, @"Saved to camera roll!", @"Tap here to go to camera roll.", [UIImage systemImageNamed:@"checkmark.circle.fill"], [NSURL URLWithString:@"photos-redirect://"]);
                        });
                        [fm removeItemAtPath:videoPath error:nil];
                        if (hasAudio) [fm removeItemAtPath:audioPath error:nil];
                        [fm removeItemAtPath:fallbackPath error:nil];
                    } else {
                        os_log(OS_LOG_DEFAULT, "[Theta] SaveVideo: fallback import failed code=%ld reason=%{public}s",
                               (long)error.code, error.localizedDescription.UTF8String ?: "(none)");
                        dispatch_async(dispatch_get_main_queue(), ^{
                            showCompletionToast(progressToast, NO, @"Error", @"Failed to save to camera roll", [UIImage systemImageNamed:@"exclamationmark.triangle"], nil);
                        });
                    }
                    finishJob();
                    dispatch_semaphore_signal(semaphore);
                });
                });
            }
        }];
    });
}

static void downloadMedia(id self) {
	@try {
        NSMutableArray *igvideos = [NSMutableArray array];

        IGFeedItemUFICell *cell = [self valueForKey:@"delegate"];
		if (!cell) {
			return;
		}
        IGFeedItemUFICellConfigurableDelegateImpl *delegateImpl = [cell valueForKey:@"delegate"];
		if (!delegateImpl) {
			return;
		}
        IGMedia *currentMedia;
        if ([delegateImpl isKindOfClass:NSClassFromString(@"IGFeedItemUFICellConfigurableDelegateImpl")]) {
            currentMedia = [delegateImpl valueForKey:@"_media"];
        } else if ([delegateImpl isKindOfClass:NSClassFromString(@"IGFeedSectionController")]) {
            currentMedia = [[delegateImpl performSelector:@selector(mediaCell)] valueForKey:@"_media"];
        }

        if (!currentMedia) {
            return;
        }

        NSMutableArray *mediaItems = [NSMutableArray array];
        NSMutableArray *regularItems = [NSMutableArray array];
        NSString *toastTitle = currentMedia.items.count > 1 ? @"Fetching media..." : @"Saving media...";
        
        // Check if download is already in progress BEFORE showing toast to prevent flash
        if ([ThetaHelper isGlobalDownloadInProgress]) {
            // Show the "download in progress" notification immediately without the "saving media" flash
            [ThetaHelper tryBeginGlobalDownloadOrNotify];
            return;
        }
        
        if (ENABLED(@"Show Banners")) {
            UIImage *fetchingImage = [UIImage systemImageNamed:@"arrow.clockwise"];
            [ThetaHelper showToastWithTitle:toastTitle subtitle:@"This will only take a second." icon:fetchingImage autoHide:4 openURL:nil];
        }

        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            @autoreleasepool {
                for (IGPostItem *media in currentMedia.items) {
                    NSURL *url = nil;
                    UIImage *preview = nil;
                    BOOL isVideo = NO;

                    BOOL handled = NO;

                    if (!handled && [media respondsToSelector:@selector(itemMediaType)]) {
                        if (media.itemMediaType == 1) {
                            IGPhoto *photo = media.photo;
                            NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                            if (originalImageVersions.count > 1) {
                                id photoURL = [originalImageVersions lastObject];
                                url = [photoURL valueForKey:@"url"];
                                if (url) {
                                    NSData *imageData = [NSData dataWithContentsOfURL:url];
                                    if (imageData) {
                                        preview = [UIImage imageWithData:imageData];
                                    }
                                }
                            }
                        } else if (media.itemMediaType == 2) {
                            IGVideo *video = media.video;
                            [igvideos addObject:video];
                            isVideo = YES;
                        }
                        handled = YES;
                    }

                    if (!handled && [media respondsToSelector:@selector(mediaType)]) {
                        if (media.mediaType == 1) {
                            IGPhoto *photo = media.photo;
                            NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                            if (originalImageVersions.count > 1) {
                                id photoURL = [originalImageVersions lastObject];
                                url = [photoURL valueForKey:@"url"];
                                if (url) {
                                    NSData *imageData = [NSData dataWithContentsOfURL:url];
                                    if (imageData) {
                                        preview = [UIImage imageWithData:imageData];
                                    }
                                }
                            }
                        } else if (media.mediaType == 2) {
                            IGVideo *video = media.video;
                            [igvideos addObject:video];
                            isVideo = YES;
                        }
                        handled = YES;
                    }

                    // Add to appropriate arrays
                    if (url || isVideo) {
                        // Count all items for total count
                        NSDictionary *mediaDict = @{ @"url": url ? url.absoluteString : @"", @"preview": preview ?: [UIImage systemImageNamed:@"photo"] };
                        [mediaItems addObject:mediaDict];
                        
                        // Add non-video items to regularItems
                        if (!isVideo && url) {
                            [regularItems addObject:mediaDict];
                        }
                    }
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!weakSelf) return;

                    NSInteger totalItems = igvideos.count + regularItems.count;
                    
                    // Handle single item cases
                    if (totalItems == 1) {
                        if (igvideos.count == 1) {
                            downloadHDVideo(igvideos.firstObject);
                        } else if (regularItems.count == 1) {
                            NSDictionary *mediaDict = regularItems.firstObject;
                            NSURL *url = [NSURL URLWithString:mediaDict[@"url"]];
                            if (url) {
                                MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] init];
                                // Guard for camera roll save via mediaSelectionVC helper
                                if (![ThetaHelper tryBeginGlobalDownloadOrNotify]) {
                                    return;
                                }
                                [mediaSelectionVC downloadMediaToTemp:url completion:^(NSString *filePath, NSString *fileExtension){
                                    [ThetaHelper endGlobalDownload];
                                    if (ENABLED(@"Show Banners")) {
                                        NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                        if (saveMethod == 0) {
                                            [ThetaHelper showToastWithTitle:@"Saved to camera roll!" subtitle:@"Tap here to go to camera roll." icon:[UIImage systemImageNamed:@"checkmark.circle.fill"] autoHide:4 openURL:[NSURL URLWithString:@"photos-redirect://"]];
                                        } else {
                                            [ThetaHelper showToastWithTitle:@"Saved!" subtitle:@"Saved to Documents." icon:[UIImage systemImageNamed:@"checkmark.circle.fill"] autoHide:4 openURL:nil];
                                        }
                                    }
                                }];
                            }
                        }
                        return;
                    }
                    
                    // Handle multiple items
                    if (totalItems > 1) {
                        if (igvideos.count > 0) {
                            // Preload HD video thumbnails before showing the view controller
                            [MediaSelectionViewController preloadHDVideoThumbnails:igvideos completion:^{
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] initWithMediaItems:regularItems hdVideos:igvideos withCount:totalItems];
                                    UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:mediaSelectionVC];
                                    [[ThetaHelper topViewController] presentViewController:navController animated:YES completion:nil];
                                });
                            }];
                        } else {
                            MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] initWithMediaItems:regularItems withCount:totalItems];
                            UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:mediaSelectionVC];
                            [[ThetaHelper topViewController] presentViewController:navController animated:YES completion:nil];
                        }
                    }
                });
            }
        });
    } @catch (NSException *exception) {
        NSLog(@"Error: %@", exception);
    }
}

static void fullscreenMediaItem(id self) {
    @try {
        IGFeedItemUFICell *cell = [self valueForKey:@"delegate"];
        IGFeedItemPageIndicator *pageControl = [cell valueForKey:@"_pageControl"];
        NSUInteger currentIndex = [[pageControl valueForKey:@"_currentPage"] unsignedIntegerValue];
        IGFeedItemUFICellConfigurableDelegateImpl *delegateImpl = [cell valueForKey:@"delegate"];
        IGMedia *currentMedia;
        if ([delegateImpl isKindOfClass:NSClassFromString(@"IGFeedItemUFICellConfigurableDelegateImpl")]) {
            currentMedia = [delegateImpl valueForKey:@"_media"];
        } else if ([delegateImpl isKindOfClass:NSClassFromString(@"IGFeedSectionController")]) {
            currentMedia = [[delegateImpl performSelector:@selector(mediaCell)] valueForKey:@"_media"];
        }

        IGPostItem *media = [currentMedia.items objectAtIndex:currentIndex];
        NSURL *url = nil;

        if ([media respondsToSelector:@selector(itemMediaType)]) {
            if (media.itemMediaType == 1) {
                IGPhoto *photo = media.photo;
                NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                if (originalImageVersions.count > 1) {
                    id photoURL = [originalImageVersions lastObject];
                    url = [photoURL valueForKey:@"url"];
                }
            } else if (media.itemMediaType == 2) {
                IGVideo *video = media.video;
                NSSet *videoURLs = [video allVideoURLs];
                url = [videoURLs anyObject];
            }
        }

        if ([media respondsToSelector:@selector(mediaType)]) {
            if (media.mediaType == 1) {
                IGPhoto *photo = media.photo;
                NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                if (originalImageVersions.count > 1) {
                    id photoURL = [originalImageVersions lastObject];
                    url = [photoURL valueForKey:@"url"];
                }
            } else if (media.mediaType == 2) {
                IGVideo *video = media.video;
                NSSet *videoURLs = [video allVideoURLs];
                url = [videoURLs anyObject];
            }	
        }

        MediaViewController *mediaVC = [MediaViewController new];
        [mediaVC initWithMediaURL:url];
        mediaVC.modalPresentationStyle = UIModalPresentationFullScreen;
        [[ThetaHelper topViewController] presentViewController:mediaVC animated:YES completion:nil];
    } @catch (NSException *exception) {
        NSLog(@"Error: %@", exception);
    }
}

static void (*orig_savePost)(id self, SEL _cmd);
static void hook_savePost(id self, SEL _cmd) {
    if (orig_savePost) orig_savePost(self, _cmd);

    if (ENABLED(@"Hide Repost Button")) {
        id repostView = ThetaValueForKey(self, @"_repostView");
        if ([repostView respondsToSelector:@selector(setHidden:)]) {
            [repostView setHidden:YES];
        }
    }

    // Don't touch KVC unless a save/fullscreen feature is on — _sendView throws on many UFI layouts.
    if (!(ENABLED(@"Save Media") || ENABLED(@"Fullscreen Posts"))) {
        return;
    }

    if ([self viewWithTag:999] != nil) {
        return;
    }

    UIView *sendView = ThetaValueForKey(self, @"_sendView");
    if (![sendView isKindOfClass:[UIView class]]) {
        sendView = ThetaValueForKey(self, @"sendView");
    }
    if (![sendView isKindOfClass:[UIView class]]) {
        return;
    }

    UIButton *downloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    downloadButton.tag = 999;
    [downloadButton setTintColor:UIColor.labelColor];
    
    // Use iOS 16+ SF Symbol with fallback for older versions
    UIImage *buttonImage;
    if (@available(iOS 16.0, *)) {
        buttonImage = [UIImage systemImageNamed:@"arrow.down.to.line"];
    } else {
        // Fallback for iOS 15 - use a different symbol or create a custom image
        buttonImage = [UIImage systemImageNamed:@"arrow.down"];
    }
    [downloadButton setImage:buttonImage forState:UIControlStateNormal];
    
    [downloadButton setTranslatesAutoresizingMaskIntoConstraints:NO];

    ThetaSetCaptureHiding(downloadButton);
    if (ENABLED(@"Save Media") || ENABLED(@"Fullscreen Posts")) {
		[self addSubview:downloadButton];
        [NSLayoutConstraint activateConstraints:@[
            [downloadButton.topAnchor constraintEqualToAnchor:sendView.topAnchor constant:3],
            [downloadButton.leadingAnchor constraintEqualToAnchor:sendView.trailingAnchor],
            [downloadButton.widthAnchor constraintEqualToConstant:40],
            [downloadButton.heightAnchor constraintEqualToConstant:40]
        ]];
        
        // Only set up the menu if the button was successfully added
        if (downloadButton.superview) {
            NSMutableArray *actions = [NSMutableArray array];

            if (ENABLED(@"Save Media")) {
                __weak typeof(self) weakSelf = self;
                
                // Use iOS 16+ SF Symbol with fallback for older versions
                UIImage *actionImage;
                if (@available(iOS 16.0, *)) {
                    actionImage = [UIImage systemImageNamed:@"arrow.down.to.line"];
                } else {
                    actionImage = [UIImage systemImageNamed:@"arrow.down"];
                }
                
                UIAction *downloadBtn = [UIAction actionWithTitle:@"Download Media"
                                                        image:actionImage
                                                    identifier:nil
                                                        handler:^(__kindof UIAction * _Nonnull action) {
                                                            downloadMedia(weakSelf);
                                                        [ThetaHelper performHapticFeedbackIfEnabled];
                                                        }];
                [actions addObject:downloadBtn];
            }

            if (ENABLED(@"Fullscreen Posts")) {
                __weak typeof(self) weakSelf = self;
                
                // Use iOS 16+ SF Symbol with fallback for older versions
                UIImage *fullscreenImage;
                if (@available(iOS 16.0, *)) {
                    fullscreenImage = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"];
                } else {
                    // Fallback for iOS 15 - use a different symbol
                    fullscreenImage = [UIImage systemImageNamed:@"arrow.up.left"];
                }
                
                UIAction *fullscreenBtn = [UIAction actionWithTitle:@"Fullscreen Current Media"
                                                            image:fullscreenImage
                                                        identifier:nil
                                                        handler:^(__kindof UIAction * _Nonnull action) {
                                                                fullscreenMediaItem(weakSelf);
                                                            [ThetaHelper performHapticFeedbackIfEnabled];
                                                        }];
                [actions addObject:fullscreenBtn];
            }

            UIMenu *mainMenu = [UIMenu menuWithTitle:@"" children:actions];
            [downloadButton setMenu:mainMenu];
            downloadButton.showsMenuAsPrimaryAction = YES;
        }
    }
}

static IGMedia *theta_sundialMediaFromUFI(id ufi);

static void downloadSundialMedia(id self) {
    os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: downloadSundialMedia ufi=%{public}s", self ? class_getName([self class]) : "nil");
    IGMedia *media = theta_sundialMediaFromUFI(self);
    if (!media) {
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: no media found, giving up");
        [ThetaHelper showToastWithTitle:@"Couldn't download" subtitle:@"Theta could not find this reel's media." icon:nil autoHide:3 openURL:nil];
        return;
    }
    
    // Create thread-safe arrays with synchronization queue
    NSMutableArray *hdvideoss = [NSMutableArray array];
    NSMutableArray *normalItems = [NSMutableArray array];
    dispatch_queue_t syncQueue = dispatch_queue_create("com.theta.mediaSync", DISPATCH_QUEUE_SERIAL);

    NSArray *mediaItems = [media valueForKey:@"items"];
    if (!mediaItems || mediaItems.count == 0) {
        NSLog(@"Error: No media items found");
        return;
    }
    
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        for (IGPostItem *mediaItem in mediaItems) {
            if (!mediaItem) continue;
            
            NSURL *url = nil;
            UIImage *preview = nil;
            IGVideo *video = nil;

            BOOL handled = NO;

            if (!handled && [mediaItem respondsToSelector:@selector(itemMediaType)]) {
                if (mediaItem.itemMediaType == 1) {
                    IGPhoto *photo = mediaItem.photo;
                    if (photo) {
                        NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                        if (originalImageVersions.count > 1) {
                            id photoURL = [originalImageVersions lastObject];
                            url = [photoURL valueForKey:@"url"];
                            if (url) {
                                NSData *imageData = [NSData dataWithContentsOfURL:url];
                                if (imageData) {
                                    preview = [UIImage imageWithData:imageData];
                                }
                            }
                        }
                    }
                } else if (mediaItem.itemMediaType == 2) {
                    video = mediaItem.video;
                    if (video) {
                        dispatch_sync(syncQueue, ^{
                            [hdvideoss addObject:video];
                        });
                    }
                }
                handled = YES;
            }

            if (!handled && [mediaItem respondsToSelector:@selector(mediaType)]) {
                if (mediaItem.mediaType == 1) {
                    IGPhoto *photo = mediaItem.photo;
                    if (photo) {
                        NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                        if (originalImageVersions.count > 1) {
                            id photoURL = [originalImageVersions lastObject];
                            url = [photoURL valueForKey:@"url"];
                            if (url) {
                                NSData *imageData = [NSData dataWithContentsOfURL:url];
                                if (imageData) {
                                    preview = [UIImage imageWithData:imageData];
                                }
                            }
                        }
                    }
                } else if (mediaItem.mediaType == 2) {
                    video = mediaItem.video;
                    if (video) {
                        dispatch_sync(syncQueue, ^{
                            [hdvideoss addObject:video];
                        });
                    }
                }
                handled = YES;
            }

            if (url) {
                NSDictionary *mediaDict = @{ @"url": url.absoluteString, @"preview": preview ?: [UIImage systemImageNamed:@"photo"] };
                dispatch_sync(syncQueue, ^{
                    [normalItems addObject:mediaDict];
                });
            }
        }
        
        // Process results on main queue with thread-safe copies
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            
            // Create thread-safe copies of arrays
            __block NSArray *finalHDVideos = nil;
            __block NSArray *finalNormalItems = nil;
            dispatch_sync(syncQueue, ^{
                finalHDVideos = [hdvideoss copy];
                finalNormalItems = [normalItems copy];
            });

            // Handle single HD video
            if (finalHDVideos.count == 1) {
                IGVideo *video = finalHDVideos.firstObject;
                if (video) {
                    downloadHDVideo(video);
                }
            } 
            // Handle multiple HD videos
            else if (finalHDVideos.count > 1) {
                [MediaSelectionViewController preloadHDVideoThumbnails:finalHDVideos completion:^{
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!weakSelf) return;
                        MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] initWithMediaItems:finalNormalItems hdVideos:finalHDVideos withCount:mediaItems.count];
                        if (mediaSelectionVC) {
                            UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:mediaSelectionVC];
                            if (navController) {
                                [[ThetaHelper topViewController] presentViewController:navController animated:YES completion:nil];
                            }
                        }
                    });
                }];
            }
            
            // Handle single media item (non-HD)
            if (mediaItems.count == 1 && finalHDVideos.count == 0) {
                IGPostItem *mediaItem = mediaItems.firstObject;
                if (!mediaItem) return;
                
                NSURL *url = nil;
                // Extract URL from the actual media item, not from normalItems array
                if ([mediaItem respondsToSelector:@selector(itemMediaType)]) {
                    if (mediaItem.itemMediaType == 1) {
                        IGPhoto *photo = mediaItem.photo;
                        if (photo) {
                            NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                            if (originalImageVersions.count > 1) {
                                id photoURL = [originalImageVersions lastObject];
                                url = [photoURL valueForKey:@"url"];
                            }
                        }
                    }
                } else if ([mediaItem respondsToSelector:@selector(mediaType)]) {
                    if (mediaItem.mediaType == 1) {
                        IGPhoto *photo = mediaItem.photo;
                        if (photo) {
                            NSArray *originalImageVersions = [photo valueForKey:@"_originalImageVersions"];
                            if (originalImageVersions.count > 1) {
                                id photoURL = [originalImageVersions lastObject];
                                url = [photoURL valueForKey:@"url"];
                            }
                        }
                    }
                }
                
                if (url) {
                    MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] init];
                    if (mediaSelectionVC) {
                        [mediaSelectionVC downloadMediaToTemp:url completion:^(NSString *filePath, NSString *fileExtension){
                            if (ENABLED(@"Show Banners")) {
                                NSInteger saveMethod = [[NSUserDefaults standardUserDefaults] integerForKey:@"Save Method_SegmentIndex"];
                                if (saveMethod == 0) {
                                    [ThetaHelper showToastWithTitle:@"Saved to camera roll!" subtitle:@"Tap here to go to camera roll." icon:[UIImage systemImageNamed:@"checkmark.circle.fill"] autoHide:4 openURL:[NSURL URLWithString:@"photos-redirect://"]];
                                } else {
                                    [ThetaHelper showToastWithTitle:@"Saved!" subtitle:@"Saved to Documents." icon:[UIImage systemImageNamed:@"checkmark.circle.fill"] autoHide:4 openURL:nil];
                                }
                            }
                        }];
                    }
                }
            }

            // Handle multiple media items
            if (mediaItems.count > 1) {
                // Preload HD video thumbnails before showing the view controller
                if (finalHDVideos.count > 0) {
                    [MediaSelectionViewController preloadHDVideoThumbnails:finalHDVideos completion:^{
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!weakSelf) return;
                            MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] initWithMediaItems:finalNormalItems hdVideos:finalHDVideos withCount:mediaItems.count];
                            if (mediaSelectionVC) {
                                UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:mediaSelectionVC];
                                if (navController) {
                                    [[ThetaHelper topViewController] presentViewController:navController animated:YES completion:nil];
                                }
                            }
                        });
                    }];
                } else if (finalNormalItems.count > 0) {
                    MediaSelectionViewController *mediaSelectionVC = [[MediaSelectionViewController alloc] initWithMediaItems:finalNormalItems withCount:mediaItems.count];
                    if (mediaSelectionVC) {
                        UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:mediaSelectionVC];
                        if (navController) {
                            [[ThetaHelper topViewController] presentViewController:navController animated:YES completion:nil];
                        }
                    }
                }
            }
        });
    });
}

/// Removes the whole repost “column” from a horizontal `UIStackView` so space collapses (same idea as HideTabs `theta_detachTabSlotForLabel`).
static void theta_sundialDetachRepostUFISlot(UIView *start, UIView *ufiRoot) {
    if (!start || !ufiRoot || ![start isDescendantOfView:ufiRoot]) {
        return;
    }
    Class stackClass = NSClassFromString(@"UIStackView");
    UIView *v = start;
    while (v.superview && v.superview != ufiRoot) {
        UIView *p = v.superview;
        if (stackClass && [p isKindOfClass:stackClass]) {
            if ([p respondsToSelector:@selector(removeArrangedSubview:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [p performSelector:@selector(removeArrangedSubview:) withObject:v];
#pragma clang diagnostic pop
            }
            [v removeFromSuperview];
            return;
        }
        if (p.subviews.count >= 2U) {
            [v removeFromSuperview];
            return;
        }
        v = p;
    }
    if (v.superview == ufiRoot && ufiRoot.subviews.count >= 2U) {
        [v removeFromSuperview];
    }
}

/// `_lazyRepostCountButton` is often a non-`UIView` wrapper; the real subtree is under ivar `_view`.
static UIView *theta_sundialLazyRepostCountInnerView(id lazyRepostCountButton) {
    if (!lazyRepostCountButton) {
        return nil;
    }
    @try {
        id inner = [lazyRepostCountButton valueForKey:@"_view"];
        if ([inner isKindOfClass:[UIView class]]) {
            return (UIView *)inner;
        }
    } @catch (__unused NSException *e) {
    }
    if ([lazyRepostCountButton isKindOfClass:[UIView class]]) {
        return (UIView *)lazyRepostCountButton;
    }
    return nil;
}

/// Count is often a *separate* horizontal stack item from the main repost control — detach both.
static void theta_sundialStripLazyRepostCountIfPresent(UIView *ufi) {
    if (!ufi) {
        return;
    }
    id lazyCount = nil;
    @try {
        lazyCount = [ufi valueForKey:@"_lazyRepostCountButton"];
    } @catch (__unused NSException *e) {
    }
    UIView *lazyInner = theta_sundialLazyRepostCountInnerView(lazyCount);
    if (lazyInner && [lazyInner isDescendantOfView:ufi]) {
        theta_sundialDetachRepostUFISlot(lazyInner, ufi);
    }
}

static void theta_sundialHideRepostControls(UIView *ufi) {
    id repost = nil;
    id lazyCount = nil;
    @try {
        repost = [ufi valueForKey:@"_repostButton"];
    } @catch (__unused NSException *e) {
    }
    @try {
        lazyCount = [ufi valueForKey:@"_lazyRepostCountButton"];
    } @catch (__unused NSException *e) {
    }

    if ([repost isKindOfClass:[UIView class]] && [(UIView *)repost isDescendantOfView:ufi]) {
        theta_sundialDetachRepostUFISlot((UIView *)repost, ufi);
    }

    @try {
        lazyCount = [ufi valueForKey:@"_lazyRepostCountButton"];
    } @catch (__unused NSException *e) {
    }
    {
        UIView *lazyInner = theta_sundialLazyRepostCountInnerView(lazyCount);
        if (lazyInner && [lazyInner isDescendantOfView:ufi]) {
            theta_sundialDetachRepostUFISlot(lazyInner, ufi);
        }
    }

    @try {
        id lazyBtn = [ufi valueForKey:@"_lazyRepostCountButton"];
        UIView *inner = theta_sundialLazyRepostCountInnerView(lazyBtn);
        if (inner) {
            inner.hidden = YES;
            inner.alpha = 0;
            inner.userInteractionEnabled = NO;
            [inner removeFromSuperview];
        }
    } @catch (__unused NSException *inner) {
    }
    @try {
        id v = [ufi valueForKey:@"_repostButton"];
        if ([v isKindOfClass:[UIView class]]) {
            UIView *uv = (UIView *)v;
            uv.hidden = YES;
            uv.alpha = 0;
            uv.userInteractionEnabled = NO;
            [uv removeFromSuperview];
        }
    } @catch (__unused NSException *inner) {
    }

    SEL invSel = @selector(invalidateIntrinsicContentSize);
    if ([ufi respondsToSelector:invSel]) {
        ((void (*)(id, SEL))objc_msgSend)(ufi, invSel);
    }
    [ufi setNeedsLayout];
    [ufi layoutIfNeeded];
}

static const void *kThetaDownloadButtonBottomConstraintKey = &kThetaDownloadButtonBottomConstraintKey;
static CGFloat const kThetaDownloadButtonGap = 15.0;

/// The download button is added with `addSubview:`, so it draws above its siblings and wins
/// hit-testing. It was anchored a fixed distance above the like button, which assumed the slot
/// directly above like was free — on IG 442 that slot is the repost control, so the button
/// covered repost and swallowed taps meant for it.
///
/// Rather than hard-code a different neighbour (which the next IG release would invalidate
/// again), detect an actual collision after layout and lift the button clear of it. Moving it
/// fully above the colliding view means it no longer intersects, so this settles in one step;
/// the epsilon guard stops sub-pixel drift from re-entering layout forever, which is the bug
/// fixed in ToastDismiss.m.
static void theta_repositionDownloadButtonClearOfSiblings(UIView *ufi) {
    UIView *downloadButton = [ufi viewWithTag:999];
    if (!downloadButton || downloadButton.superview != ufi) {
        return;
    }
    NSLayoutConstraint *bottom = objc_getAssociatedObject(downloadButton, kThetaDownloadButtonBottomConstraintKey);
    if (![bottom isKindOfClass:[NSLayoutConstraint class]]) {
        return;
    }

    CGRect me = downloadButton.frame;
    if (CGRectIsEmpty(me)) {
        return;
    }

    CGFloat topmostCollision = CGFLOAT_MAX;
    for (UIView *sibling in ufi.subviews) {
        if (sibling == downloadButton || sibling.hidden || sibling.alpha <= 0.01) {
            continue;
        }
        CGRect f = sibling.frame;
        if (CGRectIsEmpty(f) || !CGRectIntersectsRect(f, me)) {
            continue;
        }
        topmostCollision = MIN(topmostCollision, CGRectGetMinY(f));
    }
    if (topmostCollision == CGFLOAT_MAX) {
        return; // nothing overlapping — leave the existing placement alone
    }

    CGFloat desiredBottom = topmostCollision - kThetaDownloadButtonGap;
    if (desiredBottom - CGRectGetHeight(me) < 0) {
        return; // would push the button off the top of the UFI; overlapping beats invisible
    }
    CGFloat delta = desiredBottom - CGRectGetMaxY(me);
    if (fabs(delta) < 0.5) {
        return;
    }
    bottom.constant += delta;
}

static void (*orig_sundialUFILayoutSubviews)(id self, SEL _cmd);
static void hook_sundialUFILayoutSubviews(id self, SEL _cmd) {
    orig_sundialUFILayoutSubviews(self, _cmd);
    @try {
        if (ENABLED(@"Hide Repost Button")) {
            theta_sundialStripLazyRepostCountIfPresent((UIView *)self);
        }
        if (ENABLED(@"Save Media")) {
            theta_repositionDownloadButtonClearOfSiblings((UIView *)self);
        }
    } @catch (__unused NSException *e) {
    }
}

/// The IGMedia a holder object carries, if any: KVC first (safe for non-object ivars), then the raw
/// ivar for Swift stored properties KVC cannot see.
static IGMedia *theta_mediaFromHolder(id holder) {
    if (!holder) return nil;
    Class mediaCls = objc_getClass("IGMedia");
    if (mediaCls && [holder isKindOfClass:mediaCls]) return holder;
    for (NSString *key in @[@"media", @"_media"]) {
        id value = ThetaValueForKey(holder, key);
        if (value && (!mediaCls || [value isKindOfClass:mediaCls])) return value;
    }
    id value = ThetaObjectIvar(holder, @[@"media", @"_media"]);
    if (value && mediaCls && [value isKindOfClass:mediaCls]) return value;
    return nil;
}

/// 457.1 dropped `_media` / `-media` from IGSundialViewerControlsOverlayController (the UFI's delegate);
/// it now holds `_mediaViewModel`, so the reel's IGMedia is one hop further in.
static IGMedia *theta_sundialMediaFromUFI(id ufi) {
    if (!ufi) return nil;
    IGMedia *media = nil;
    id delegate = ThetaValueForKey(ufi, @"delegate");
    media = theta_mediaFromHolder(delegate);
    NSString *route = media ? @"delegate" : nil;
    id mediaViewModel = nil;
    if (!media) {
        mediaViewModel = ThetaValueForKey(delegate, @"mediaViewModel");
        if (!mediaViewModel) mediaViewModel = ThetaObjectIvar(delegate, @[@"_mediaViewModel", @"mediaViewModel"]);
        media = theta_mediaFromHolder(mediaViewModel);
        if (media) route = @"delegate.mediaViewModel";
    }
    if (!media) {
        id dvm = ThetaValueForKey(delegate, @"viewModel");
        if (!dvm) dvm = ThetaObjectIvar(delegate, @[@"_viewModel", @"viewModel"]);
        media = theta_mediaFromHolder(dvm);
        if (media) route = @"delegate.viewModel";
    }
    if (!media) {
        id viewModel = ThetaValueForKey(ufi, @"viewModel");
        if (!viewModel) viewModel = ThetaObjectIvar(ufi, @[@"viewModel", @"_viewModel"]);
        media = theta_mediaFromHolder(viewModel);
        if (media) route = @"ufi.viewModel";
    }
    os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: media via %{public}s delegate=%{public}s mediaViewModel=%{public}s",
           route ? route.UTF8String : "(none)",
           delegate ? class_getName([delegate class]) : "nil",
           mediaViewModel ? class_getName([mediaViewModel class]) : "nil");
    if (!media && mediaViewModel) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(object_getClass(mediaViewModel), &n);
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int i = 0; i < n; i++) {
            [names addObject:[NSString stringWithFormat:@"%s:%s", ivar_getName(ivars[i]) ?: "?", ivar_getTypeEncoding(ivars[i]) ?: ""]];
        }
        free(ivars);
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: mediaViewModel ivars %{public}s", [names componentsJoinedByString:@", "].UTF8String);
    }
    return media;
}

static NSArray<IGVideo *> *theta_sundialVideosFromMedia(IGMedia *media) {
    NSMutableArray<IGVideo *> *videos = [NSMutableArray array];
    NSArray *items = [media valueForKey:@"items"];
    if (![items isKindOfClass:[NSArray class]]) return videos;
    for (id mediaItem in items) {
        IGVideo *video = nil;
        @try {
            NSInteger type = 0;
            if ([mediaItem respondsToSelector:@selector(itemMediaType)]) {
                type = [[mediaItem valueForKey:@"itemMediaType"] integerValue];
            } else if ([mediaItem respondsToSelector:@selector(mediaType)]) {
                type = [[mediaItem valueForKey:@"mediaType"] integerValue];
            }
            if (type == 2) {
                video = [mediaItem valueForKey:@"video"];
            } else if (type == 0) {
                video = [mediaItem valueForKey:@"video"];
                if (![video isKindOfClass:objc_getClass("IGVideo")]) video = nil;
            }
        } @catch (__unused NSException *exception) {
            video = nil;
        }
        if (video) [videos addObject:video];
    }
    return videos;
}

static NSTimeInterval theta_igVideoDurationSeconds(id object) {
    if (!object) return 0;
    NSArray<NSString *> *keys = @[@"videoDuration", @"duration", @"length", @"videoLength", @"mediaDuration", @"_videoDuration"];
    for (NSString *key in keys) {
        id value = ThetaValueForKey(object, key);
        if (![value respondsToSelector:@selector(doubleValue)]) continue;
        double duration = [value doubleValue];
        if (duration <= 0) continue;
        if (duration > 600.0) duration /= 1000.0;
        if (duration > 0.4 && duration < 601.0) return duration;
    }
    return 0;
}

static NSArray<UIMenuElement *> *theta_reelQualityMenuElements(id ufi) {
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];

    IGMedia *media = theta_sundialMediaFromUFI(ufi);
    NSArray<IGVideo *> *videos = theta_sundialVideosFromMedia(media);
    os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: menu media=%{public}s videos=%lu",
           media ? class_getName([media class]) : "nil", (unsigned long)videos.count);
    if (videos.count != 1) {
        __weak typeof(ufi) weakUFI = ufi;
        UIAction *download = [UIAction actionWithTitle:@"Download"
                                                image:nil
                                           identifier:nil
                                              handler:^(__kindof UIAction * _Nonnull action) {
            [ThetaHelper performHapticFeedbackIfEnabled];
            downloadSundialMedia(weakUFI);
        }];
        [actions addObject:download];
        return actions;
    }

    IGVideo *video = videos.firstObject;
    NSData *manifestData = ThetaValueForKey(video, @"dashManifestData");
    NSString *manifest = [manifestData isKindOfClass:[NSData class]] ? [[NSString alloc] initWithData:manifestData encoding:NSUTF8StringEncoding] : nil;
    NSTimeInterval fallbackDuration = theta_igVideoDurationSeconds(video);
    if (fallbackDuration <= 0) fallbackDuration = theta_igVideoDurationSeconds(media);
    NSArray<ThetaDashVideoQuality *> *qualities = ThetaDashManifestVideoQualities(manifest, fallbackDuration);
    os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: manifest=%lu bytes duration=%.1f qualities=%lu",
           (unsigned long)manifest.length, fallbackDuration, (unsigned long)qualities.count);

    if (qualities.count == 0) {
        UIAction *download = [UIAction actionWithTitle:@"Download"
                                                image:nil
                                           identifier:nil
                                              handler:^(__kindof UIAction * _Nonnull action) {
            [ThetaHelper performHapticFeedbackIfEnabled];
            downloadHDVideo(video);
        }];
        [actions addObject:download];
        return actions;
    }

    NSMutableSet<NSNumber *> *qualitiesSeen = [NSMutableSet set];
    NSMutableSet<NSNumber *> *duplicateQualities = [NSMutableSet set];
    for (ThetaDashVideoQuality *quality in qualities) {
        NSNumber *key = @(quality.quality);
        if ([qualitiesSeen containsObject:key]) {
            [duplicateQualities addObject:key];
        } else {
            [qualitiesSeen addObject:key];
        }
    }

    for (ThetaDashVideoQuality *quality in qualities) {
        BOOL includeCodec = [duplicateQualities containsObject:@(quality.quality)] || quality.quality <= 0;
        NSString *title = [quality menuTitleIncludingCodec:includeCodec];
        NSString *url = [quality.url copy];
        UIAction *action = [UIAction actionWithTitle:title
                                               image:nil
                                          identifier:nil
                                             handler:^(__kindof UIAction * _Nonnull action) {
            [ThetaHelper performHapticFeedbackIfEnabled];
            os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: quality picked");
            downloadHDVideoSelectingURL(video, url);
        }];
        NSString *subtitle = [quality menuSubtitle];
        if (subtitle.length) {
            @try {
                [action setValue:subtitle forKey:@"subtitle"];
            } @catch (__unused NSException *exception) {
                title = [NSString stringWithFormat:@"%@  %@", title, subtitle];
                action = [UIAction actionWithTitle:title
                                             image:nil
                                        identifier:nil
                                           handler:^(__kindof UIAction * _Nonnull action) {
                    [ThetaHelper performHapticFeedbackIfEnabled];
                    downloadHDVideoSelectingURL(video, url);
                }];
            }
        }
        [actions addObject:action];
    }
    return actions;
}

static void theta_configureReelDownloadMenu(UIButton *downloadButton, id ufi) {
    if (!downloadButton) return;
    __weak typeof(ufi) weakUFI = ufi;
    UIDeferredMenuElement *deferred = [UIDeferredMenuElement elementWithProvider:^(void (^completion)(NSArray<UIMenuElement *> *elements)) {
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: menu provider start ufi=%d", weakUFI != nil);
        NSArray<UIMenuElement *> *actions = nil;
        @try {
            actions = theta_reelQualityMenuElements(weakUFI);
        } @catch (NSException *exception) {
            os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: menu provider threw %{public}s: %{public}s",
                   exception.name.UTF8String ?: "?", exception.reason.UTF8String ?: "?");
            actions = nil;
        }
        os_log(OS_LOG_DEFAULT, "[Theta] ReelDL: menu provider done items=%lu in %.0f ms",
               (unsigned long)actions.count, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
        if (actions.count == 0) {
            UIAction *fallback = [UIAction actionWithTitle:@"Download"
                                                    image:nil
                                               identifier:nil
                                                  handler:^(__kindof UIAction * _Nonnull action) {
                [ThetaHelper performHapticFeedbackIfEnabled];
                downloadSundialMedia(weakUFI);
            }];
            actions = @[fallback];
        }
        UIMenu *qualityMenu = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:actions];
        completion(@[qualityMenu]);
    }];
    UIMenu *menu = [UIMenu menuWithTitle:@"" children:@[deferred]];
    downloadButton.menu = menu;
    downloadButton.showsMenuAsPrimaryAction = YES;
}

static void (*orig_sundialViewerVerticalUFI)(IGSundialViewerVerticalUFI *self, SEL _cmd, IGSundialViewerUFIViewModel *viewModel);
static void hook_sundialViewerVerticalUFI(IGSundialViewerVerticalUFI *self, SEL _cmd, IGSundialViewerUFIViewModel *viewModel) {
    orig_sundialViewerVerticalUFI(self, _cmd, viewModel);

    if (ENABLED(@"Hide Repost Button")) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            IGSundialViewerVerticalUFI *ufi = weakSelf;
            if (!ufi) {
                return;
            }
            @try {
                // Do not use setValue:forKey: on ivars — can crash. Detach whole stack slot to avoid empty gap.
                theta_sundialHideRepostControls(ufi);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    IGSundialViewerVerticalUFI *again = weakSelf;
                    if (!again) {
                        return;
                    }
                    theta_sundialHideRepostControls(again);
                });
            } @catch (NSException *exception) {
                NSLog(@"Error hiding repost button: %@", exception);
            }
        });
    }

    @try {
        if (ENABLED(@"Save Media")) {
            if ([self viewWithTag:999] != nil) {
				return;
			}

			UIButton *downloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
			downloadButton.tag = 999;
			[downloadButton setTintColor:UIColor.labelColor];
			[downloadButton setImage:[UIImage systemImageNamed:@"arrow.down"] forState:UIControlStateNormal];
			[downloadButton setTranslatesAutoresizingMaskIntoConstraints:false];
			downloadButton.layer.shadowColor = [UIColor blackColor].CGColor;
			downloadButton.layer.shadowOpacity = 0.4;
			downloadButton.layer.shadowOffset = CGSizeMake(-2, 0);
			downloadButton.layer.shadowRadius = 3;
			downloadButton.layer.masksToBounds = NO;

			ThetaSetCaptureHiding(downloadButton);
			[self addSubview:downloadButton];
            theta_configureReelDownloadMenu(downloadButton, self);

			// Keep the bottom constraint around: theta_repositionDownloadButtonClearOfSiblings
			// nudges its constant at layout time if this placement lands on another control.
			NSLayoutConstraint *bottomConstraint = nil;
			if ([self respondsToSelector:@selector(ufiLikeButton)]) {
				bottomConstraint = [downloadButton.bottomAnchor constraintEqualToAnchor:self.ufiLikeButton.topAnchor constant:15];
			} else if ([self respondsToSelector:@selector(likeButton)]) {
				UIButton *likeButton = [self valueForKey:@"likeButton"];
				bottomConstraint = [downloadButton.bottomAnchor constraintEqualToAnchor:likeButton.topAnchor];
			}

			if (bottomConstraint) {
				[NSLayoutConstraint activateConstraints:@[
					[downloadButton.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
					bottomConstraint,
					[downloadButton.widthAnchor constraintEqualToConstant:44],
					[downloadButton.heightAnchor constraintEqualToConstant:44],
				]];
				objc_setAssociatedObject(downloadButton, kThetaDownloadButtonBottomConstraintKey,
				                         bottomConstraint, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			}
        }
    } @catch (NSException *exception) {
        NSLog(@"Error: %@", exception);
    }
}

void THRegisterSavePostHook(void) {
    NullHookMessageIfPresent(objc_getClass("IGUFIInteractionCountsView"), @selector(layoutSubviews), (void *)hook_savePost, &orig_savePost);
}

void THRegisterSundialViewerUFIHooks(void) {
    Class ufiClass = ThetaFirstClass(@[
        @"_TtC26IGSundialViewerVerticalUFI26IGSundialViewerVerticalUFI",
        @"IGSundialViewerVerticalUFI"
    ]);
    NullHookMessageIfPresent(ufiClass, @selector(configureWithViewModel:), (void *)hook_sundialViewerVerticalUFI, &orig_sundialViewerVerticalUFI);
    NullHookMessageIfPresent(ufiClass, @selector(layoutSubviews), (void *)hook_sundialUFILayoutSubviews, &orig_sundialUFILayoutSubviews);
}
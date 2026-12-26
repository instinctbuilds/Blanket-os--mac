/* BOAgentLink.h - the app's end of the agent connection.
 *
 * The OS dials the Mac from boot and keeps dialling; the listener on this side
 * is what an agent connects to. This class owns that listener: it starts it,
 * asks it what is going on, and ends it. It keeps no state of its own about
 * whether an agent is attached - the listener is the only thing that knows, and
 * a second copy of the truth is how a window ends up saying "attached" about a
 * connection that ended.
 *
 * SEE-CONNECT.md in the tree is the contract; the four states below are its
 * whole interface.
 */
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, BOAgentState) {
    BOAgentStateOff = 0,    /* the listener is not running: the app's own state, not the OS's */
    BOAgentStateWaiting,    /* nothing has dialled from the OS yet */
    BOAgentStateDialling,   /* something dialled, handshake unfinished */
    BOAgentStateReady,      /* the OS is attached, no agent has spoken */
    BOAgentStateAttached,   /* an agent named itself and is driving */
    BOAgentStateAttachedWithoutOS,  /* an agent is on and no OS has ever dialled (guest_ever false) */
    BOAgentStateOSGone,             /* the OS dialled and its link is down now (guest.link "down") */
};

@interface BOAgentLink : NSObject

/* Start the listener if it is not already up. Returns NO when it could not be
 * started at all, and says why in lastError. */
- (BOOL)startWithError:(NSString **)lastError;

/* Ask the listener to stop listening. The OS is untouched and keeps trying -
 * the OS has no off switch by design. */
- (void)endConnection;

/* One status read. Blocking; call it off the main thread. Updates state and
 * agentName from the listener's own answer. */
- (void)poll;

@property (nonatomic, readonly) BOAgentState state;
@property (nonatomic, readonly, copy) NSString *agentName;   /* nil unless attached */
@property (nonatomic, readonly) BOOL running;                /* the listener process */
@property (nonatomic, readonly, copy) NSString *socketPath;

/* The sentence a person reads for the current state. Never says "off" or
 * "disconnected" about the OS: ending the connection stops the Mac listening,
 * it does not stop the OS. */
- (NSString *)stateSentence;

@end
